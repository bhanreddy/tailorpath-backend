CREATE EXTENSION IF NOT EXISTS btree_gist;

ALTER TABLE public.services ADD COLUMN service_policy jsonb NOT NULL DEFAULT '{"payment":"inspection","assignment":"acceptance","bufferMinutes":30,"cancellationHours":24,"rescheduleLimit":1,"includes":[],"excludes":[],"checklist":[]}',
 ADD COLUMN supported_brands text[] NOT NULL DEFAULT '{}';
ALTER TABLE public.services DROP CONSTRAINT services_machine_class_check;
ALTER TABLE public.services ADD CHECK(machine_class IN ('domestic','industrial','embroidery','overlock','motor_electrical','computerized','all'));
ALTER TABLE public.service_price_rules DROP CONSTRAINT service_price_rules_machine_class_check;
ALTER TABLE public.service_price_rules ADD CHECK(machine_class IS NULL OR machine_class IN ('domestic','industrial','embroidery','overlock','motor_electrical','computerized','all'));
ALTER TABLE public.technicians ADD COLUMN organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
 ADD COLUMN languages text[] NOT NULL DEFAULT '{}',ADD COLUMN daily_capacity smallint NOT NULL DEFAULT 6 CHECK(daily_capacity BETWEEN 1 AND 24);
ALTER TABLE public.technician_skills ADD COLUMN approved boolean NOT NULL DEFAULT false;
ALTER TABLE public.technician_availability ADD COLUMN weekday smallint CHECK(weekday BETWEEN 1 AND 7);
ALTER TABLE public.technician_availability ALTER COLUMN slot_date DROP NOT NULL;
ALTER TABLE public.technician_availability ADD CHECK ((slot_date IS NULL)<>(weekday IS NULL));
CREATE UNIQUE INDEX service_weekly_window ON public.technician_availability(technician_id,weekday,start_time) WHERE weekday IS NOT NULL;
CREATE INDEX service_availability_technician ON public.technician_availability(technician_id,slot_date,weekday);
CREATE INDEX service_verified_skill_lookup ON public.technician_skills(service_category_id,lower(brand_name),technician_id) WHERE approved AND proficiency<>'trainee';

CREATE TABLE public.service_machines (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),customer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,nickname text NOT NULL,brand text NOT NULL,model text,
 machine_class text NOT NULL CHECK(machine_class IN ('domestic','industrial','embroidery','overlock','motor_electrical','computerized')),
 purchased_on date,serial_number text,warranty_note text,created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(),archived_at timestamptz
);
CREATE INDEX service_my_machines ON public.service_machines(customer_id,id) WHERE archived_at IS NULL;
CREATE TRIGGER trg_service_machine_updated BEFORE UPDATE ON public.service_machines FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.service_pin_rules (
 service_id uuid NOT NULL REFERENCES public.services(id),pin_code char(6) NOT NULL CHECK(pin_code ~ '^[1-9][0-9]{5}$'),
 enabled boolean NOT NULL,is_active boolean NOT NULL DEFAULT true,PRIMARY KEY(service_id,pin_code)
);
CREATE TABLE public.service_calendar_blocks (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE CASCADE,
 period tstzrange NOT NULL CHECK(NOT isempty(period) AND NOT lower_inf(period) AND NOT upper_inf(period)),
 reason text NOT NULL,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX service_calendar_blocks_technician ON public.service_calendar_blocks USING gist(technician_id,period);
ALTER TABLE public.service_bookings DROP CONSTRAINT service_bookings_status_check;
ALTER TABLE public.service_bookings ADD CHECK(status IN ('requested','assigned','accepted','scheduled','en_route','arrived','inspection','quote_pending',
 'quote_approved','in_progress','completed','rejected','reassigned','cancelled','disputed','refunded','awaiting_payment','awaiting_parts',
 'completion_pending','no_show','exception'));
ALTER TABLE public.service_bookings ADD COLUMN machine_id uuid REFERENCES public.service_machines(id) ON DELETE RESTRICT,
 ADD COLUMN machine_class text,ADD COLUMN pricing_snapshot jsonb,ADD COLUMN policy_snapshot jsonb,
 ADD COLUMN reschedule_count smallint NOT NULL DEFAULT 0 CHECK(reschedule_count>=0),
 ADD COLUMN warranty_claim_id uuid,ADD COLUMN operational_reason text;
CREATE INDEX service_booking_operations ON public.service_bookings(status,scheduled_start_at,id) WHERE pricing_snapshot IS NOT NULL;

CREATE TABLE public.service_appointments (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),booking_id uuid NOT NULL REFERENCES public.service_bookings(id) ON DELETE RESTRICT,
 technician_id uuid NOT NULL REFERENCES public.technicians(id) ON DELETE RESTRICT,
 customer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 starts_at timestamptz NOT NULL,ends_at timestamptz NOT NULL,blocked_period tstzrange NOT NULL,
 status text NOT NULL CHECK(status IN ('hold','offered','scheduled','in_progress','completed','expired','cancelled','replaced','no_show')),
 expires_at timestamptz,note text,created_at timestamptz NOT NULL DEFAULT now(),
 CHECK(ends_at>starts_at AND blocked_period @> tstzrange(starts_at,ends_at,'[)')),
 CHECK((status IN ('hold','offered'))=(expires_at IS NOT NULL)),
 EXCLUDE USING gist(technician_id WITH =,blocked_period WITH &&) WHERE(status IN ('hold','offered','scheduled','in_progress')),
 EXCLUDE USING gist(customer_id WITH =,tstzrange(starts_at,ends_at,'[)') WITH &&) WHERE(status IN ('hold','offered','scheduled','in_progress'))
);
CREATE UNIQUE INDEX service_one_open_appointment ON public.service_appointments(booking_id) WHERE status IN ('hold','offered','scheduled','in_progress');
CREATE INDEX service_appointment_expiry ON public.service_appointments(expires_at,id) WHERE status IN ('hold','offered');
CREATE INDEX service_appointment_tech_calendar ON public.service_appointments(technician_id,starts_at,id);

ALTER TABLE public.booking_assignments ADD COLUMN appointment_id uuid REFERENCES public.service_appointments(id) ON DELETE RESTRICT,
 ADD COLUMN accepted_at timestamptz;
CREATE UNIQUE INDEX service_assignment_one_offer ON public.booking_assignments(appointment_id) WHERE appointment_id IS NOT NULL;

INSERT INTO public.permissions(code,domain,description) VALUES
 ('service.operations','service','Manage the service catalog, dispatch and escalations'),
 ('service.finance','service','Review technician earnings and refunds')
ON CONFLICT(code) DO NOTHING;
INSERT INTO public.role_permissions(role_id,permission_id) SELECT r.id,p.id FROM public.roles r JOIN public.permissions p ON
 (p.code='service.operations' AND r.code IN ('admin','marketplace_ops','super_admin'))
 OR (p.code='service.finance' AND r.code IN ('finance_operator','super_admin'))
ON CONFLICT DO NOTHING;

CREATE FUNCTION public.service_owned_address(p_actor uuid,p_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('recipient',recipient_name,'phone',phone_e164,'line1',line1,'line2',line2,'locality',locality,
  'city',city,'state',state,'pin',pin_code)
 FROM public.addresses WHERE id=p_id AND user_id=p_actor AND deleted_at IS NULL
$$;

CREATE FUNCTION public.service_price(p_service uuid,p_address jsonb,p_class text)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('ruleId',r.id,'currency','INR','visitMinor',r.inspection_fee_minor::text,'baseMinor',r.base_service_charge_minor::text,
  'taxBps',r.gst_rate_bps,'purpose',s.service_policy->>'payment','dueMinor',(CASE s.service_policy->>'payment'
    WHEN 'fixed' THEN r.base_service_charge_minor WHEN 'inspection' THEN r.inspection_fee_minor ELSE 0 END)::text)
 FROM public.services s JOIN public.service_categories c ON c.id=s.category_id AND c.is_active
 JOIN public.service_price_rules r ON r.is_active AND r.currency='INR' AND r.effective_from<=now()
  AND (r.effective_until IS NULL OR r.effective_until>now()) AND (r.service_id IS NULL OR r.service_id=s.id)
  AND (r.category_id IS NULL OR r.category_id=s.category_id)
  AND (r.city IS NULL OR lower(r.city)=lower(p_address->>'city'))
  AND (r.pin_prefix IS NULL OR (p_address->>'pin') LIKE r.pin_prefix||'%')
  AND (r.machine_class IS NULL OR r.machine_class IN ('all',p_class))
 WHERE s.id=p_service AND s.is_active AND s.machine_class IN ('all',p_class)
 ORDER BY r.priority,(r.service_id IS NOT NULL) DESC,length(r.pin_prefix) DESC NULLS LAST,(r.city IS NOT NULL) DESC,
  (r.category_id IS NOT NULL) DESC,(r.machine_class=p_class) DESC NULLS LAST,r.effective_from DESC,r.id
 LIMIT 1
$$;

CREATE FUNCTION public.service_candidates(p_service uuid,p_pin text,p_brand text,p_class text,p_start timestamptz,p_end timestamptz,
 p_period tstzrange,p_exclude uuid DEFAULT NULL)
RETURNS TABLE(tech_id uuid,workload bigint,experience smallint,rating numeric)
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT t.id,w.active,t.experience_years,t.rating_avg FROM public.services s
 JOIN public.service_categories c ON c.id=s.category_id AND c.is_active
 JOIN public.technician_service_areas a ON a.pin_code=p_pin AND a.is_active
 JOIN public.technicians t ON t.id=a.technician_id AND t.verification_status='approved' AND t.is_active
 JOIN public.profiles p ON p.id=t.user_id AND p.account_status='active'
 LEFT JOIN public.service_pin_rules pin ON pin.service_id=s.id AND pin.pin_code=p_pin AND pin.is_active
 LEFT JOIN public.organizations o ON o.id=t.organization_id
 CROSS JOIN LATERAL (
  SELECT count(*) AS active FROM public.service_appointments ap WHERE ap.technician_id=t.id AND ap.id IS DISTINCT FROM p_exclude
   AND ap.status IN ('hold','offered','scheduled','in_progress','completed') AND (ap.expires_at IS NULL OR ap.expires_at>now())
   AND ap.starts_at>=(date_trunc('day',p_start AT TIME ZONE 'Asia/Kolkata') AT TIME ZONE 'Asia/Kolkata')
   AND ap.starts_at<((date_trunc('day',p_start AT TIME ZONE 'Asia/Kolkata')+interval '1 day') AT TIME ZONE 'Asia/Kolkata')
 ) w
 WHERE s.id=p_service AND s.is_active AND s.machine_class IN ('all',p_class)
  AND COALESCE(pin.enabled,true) AND (cardinality(s.supported_brands)=0 OR EXISTS(SELECT 1 FROM unnest(s.supported_brands) b WHERE lower(b)=lower(p_brand)))
  AND public.identity_has_permission(t.user_id,'bookings.accept')
  AND (t.organization_id IS NULL OR (o.verification_status='approved' AND o.is_active AND EXISTS(SELECT 1 FROM public.organization_members m WHERE m.organization_id=t.organization_id AND m.user_id=t.user_id AND m.status='active'))) AND w.active<t.daily_capacity
  AND EXISTS(SELECT 1 FROM public.technician_skills x WHERE x.technician_id=t.id AND x.service_category_id=s.category_id AND x.approved
    AND x.proficiency<>'trainee' AND lower(x.brand_name) IN ('all',lower(p_brand)))
  AND EXISTS(SELECT 1 FROM public.technician_availability x WHERE x.technician_id=t.id AND x.is_available
   AND (x.slot_date=(p_start AT TIME ZONE 'Asia/Kolkata')::date OR x.weekday=extract(isodow FROM p_start AT TIME ZONE 'Asia/Kolkata'))
   AND x.start_time<=(lower(p_period) AT TIME ZONE 'Asia/Kolkata')::time
   AND x.end_time>=(upper(p_period) AT TIME ZONE 'Asia/Kolkata')::time)
  AND NOT EXISTS(SELECT 1 FROM public.technician_availability x WHERE x.technician_id=t.id AND NOT x.is_available
    AND x.slot_date=(p_start AT TIME ZONE 'Asia/Kolkata')::date AND x.start_time<(upper(p_period) AT TIME ZONE 'Asia/Kolkata')::time
    AND x.end_time>(lower(p_period) AT TIME ZONE 'Asia/Kolkata')::time)
  AND NOT EXISTS(SELECT 1 FROM public.service_calendar_blocks x WHERE x.technician_id=t.id AND x.period&&p_period)
  AND NOT EXISTS(SELECT 1 FROM public.service_appointments x WHERE x.technician_id=t.id AND x.id IS DISTINCT FROM p_exclude
    AND x.status IN ('hold','offered','scheduled','in_progress') AND (x.expires_at IS NULL OR x.expires_at>now()) AND x.blocked_period&&p_period)
  AND (lower(p_period) AT TIME ZONE 'Asia/Kolkata')::date=(upper(p_period) AT TIME ZONE 'Asia/Kolkata')::date
  AND p_end>p_start
 ORDER BY w.active,t.rating_avg DESC,t.rating_count DESC,t.experience_years DESC,t.id
$$;

CREATE FUNCTION public.service_booking_options(p_customer uuid,p_service uuid,p_address uuid,p_brand text,p_class text,p_day date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE addr jsonb; pricing jsonb; s public.services; slots jsonb; day_start timestamptz; duration interval; buffer interval;
BEGIN
 addr:=public.service_owned_address(p_customer,p_address);
 IF addr IS NULL THEN RETURN NULL; END IF;
 SELECT * INTO s FROM public.services WHERE id=p_service AND is_active;
 IF NOT FOUND THEN RETURN NULL; END IF;
 pricing:=public.service_price(p_service,addr,p_class);
 IF pricing IS NULL OR (cardinality(s.supported_brands)>0 AND NOT EXISTS(SELECT 1 FROM unnest(s.supported_brands) b WHERE lower(b)=lower(p_brand))) THEN
   RETURN jsonb_build_object('state','service_unsupported','slots','[]'::jsonb);
 END IF;
 IF EXISTS(SELECT 1 FROM public.service_pin_rules r WHERE r.service_id=p_service AND r.pin_code=addr->>'pin' AND r.is_active AND NOT r.enabled)
 OR NOT EXISTS(SELECT 1 FROM public.technician_service_areas a WHERE a.is_active AND a.pin_code=addr->>'pin') THEN
   RETURN jsonb_build_object('state','area_unsupported','slots','[]'::jsonb);
 END IF;
 IF p_day < (now() AT TIME ZONE 'Asia/Kolkata')::date OR p_day > (now() AT TIME ZONE 'Asia/Kolkata')::date+30 THEN
   RAISE EXCEPTION 'Choose a date within the next 30 days.' USING ERRCODE='TP409';
 END IF;
 day_start:=p_day::timestamp AT TIME ZONE 'Asia/Kolkata';
 duration:=make_interval(mins=>s.estimated_duration_mins); buffer:=make_interval(mins=>COALESCE((s.service_policy->>'bufferMinutes')::int,30));
 SELECT COALESCE(jsonb_agg(jsonb_build_object('start',first,'end',first+duration) ORDER BY first),'[]') INTO slots
 FROM generate_series(day_start+interval '7 hours',day_start+interval '21 hours',interval '30 minutes') first
 WHERE first>now()+interval '30 minutes' AND first+duration+buffer<day_start+interval '24 hours'
  AND NOT EXISTS(SELECT 1 FROM public.service_appointments ap WHERE ap.customer_id=p_customer
    AND ap.status IN ('hold','offered','scheduled','in_progress') AND (ap.expires_at IS NULL OR ap.expires_at>now())
    AND tstzrange(ap.starts_at,ap.ends_at,'[)')&&tstzrange(first,first+duration,'[)'))
  AND EXISTS(SELECT 1 FROM public.service_candidates(p_service,addr->>'pin',p_brand,p_class,first,first+duration,
    tstzrange(first,first+duration+buffer,'[)')));
 RETURN jsonb_build_object('state',CASE WHEN slots='[]' THEN 'no_slots' ELSE 'available' END,'slots',slots,'price',pricing,
  'priceToken',encode(sha256(convert_to((pricing||jsonb_build_object('policy',s.service_policy,'time',s.estimated_duration_mins))::text,'UTF8')),'hex'),
  'cancellationHours',COALESCE((s.service_policy->>'cancellationHours')::int,24));
END $$;

ALTER TABLE public.service_machines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.service_appointments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.service_calendar_blocks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.service_pin_rules ENABLE ROW LEVEL SECURITY;
-- Participant reads go through role-specific projections. The legacy policy admitted all historical assignments.
REVOKE ALL ON public.service_bookings,public.booking_assignments,public.service_appointments,public.service_calendar_blocks,
 public.service_pin_rules,public.service_machines,public.technician_skills,public.technician_availability FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.service_owned_address(uuid,uuid),public.service_price(uuid,jsonb,text),
 public.service_candidates(uuid,text,text,text,timestamptz,timestamptz,tstzrange,uuid),
 public.service_booking_options(uuid,uuid,uuid,text,text,date) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.services,public.service_categories,public.products TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.service_booking_options(uuid,uuid,uuid,text,text,date) TO tailorpath_api;
 END IF;
END $$;
