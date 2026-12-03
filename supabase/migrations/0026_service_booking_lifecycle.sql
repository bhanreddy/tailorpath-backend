CREATE TABLE public.service_payment_purposes (
 payment_id uuid PRIMARY KEY REFERENCES public.payments(id) ON DELETE RESTRICT,
 booking_id uuid NOT NULL REFERENCES public.service_bookings(id) ON DELETE RESTRICT,
 appointment_id uuid REFERENCES public.service_appointments(id) ON DELETE RESTRICT,
 quote_id uuid REFERENCES public.service_quotes(id) ON DELETE RESTRICT,
 purpose text NOT NULL CHECK(purpose IN ('visit','fixed','repair')),
 charge_state text NOT NULL DEFAULT 'pending' CHECK(charge_state IN ('pending','applied','reconciliation','void')),
 created_at timestamptz NOT NULL DEFAULT now(),
 CHECK ((purpose='repair')=(quote_id IS NOT NULL)),CHECK ((purpose<>'repair')=(appointment_id IS NOT NULL))
);
CREATE UNIQUE INDEX service_visit_charge_once ON public.service_payment_purposes(booking_id) WHERE purpose IN ('visit','fixed') AND charge_state<>'void';
CREATE UNIQUE INDEX service_quote_charge_once ON public.service_payment_purposes(quote_id) WHERE purpose='repair' AND charge_state<>'void';

CREATE FUNCTION public.service_notify(p_booking uuid,p_user uuid,p_event text,p_title text,p_body text,p_field boolean DEFAULT false)
RETURNS void LANGUAGE sql SET search_path=pg_catalog,public AS $$
 WITH created AS (
  INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload) VALUES('service_booking',p_booking,p_event,'{}') RETURNING id
 )
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
 SELECT p_user,CASE WHEN p_event LIKE 'service.quote.%' THEN 'quote' ELSE 'booking' END,p_title,p_body,
   (CASE WHEN p_field THEN '/identity/technician/jobs/' ELSE '/services/bookings/' END)||p_booking::text,
   jsonb_build_object('bookingId',p_booking,'eventId',created.id) FROM created
$$;

CREATE FUNCTION public.service_set_state(p_booking uuid,p_next text,p_actor uuid,p_reason text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE prev text; owner_id uuid;
BEGIN
 SELECT status,customer_id INTO prev,owner_id FROM public.service_bookings WHERE id=p_booking FOR UPDATE;
 IF prev IS NULL OR prev=p_next THEN RETURN; END IF;
 UPDATE public.service_bookings SET status=p_next,
   cancelled_at=CASE WHEN p_next='cancelled' THEN now() ELSE cancelled_at END,
   cancellation_reason=CASE WHEN p_next='cancelled' THEN p_reason ELSE cancellation_reason END,
   completed_at=CASE WHEN p_next='completed' THEN now() ELSE completed_at END,
   operational_reason=CASE WHEN p_next IN ('no_show','exception','awaiting_parts') THEN p_reason ELSE operational_reason END
 WHERE id=p_booking;
 INSERT INTO public.booking_status_history(booking_id,from_status,to_status,actor_id,notes) VALUES(p_booking,prev,p_next,p_actor,p_reason);
 PERFORM public.service_notify(p_booking,owner_id,'service.booking.'||p_next,'Service booking updated','Open your service booking for details.');
END $$;

CREATE FUNCTION public.service_add_payment(p_booking uuid,p_appointment uuid,p_quote uuid,p_purpose text,p_minor bigint) RETURNS uuid
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE payment uuid;
BEGIN
 IF p_minor<=0 OR p_minor>9007199254740991 THEN RAISE EXCEPTION 'The payable amount is invalid.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.payments(payer_user_id,source_domain,source_id,provider,amount_minor,intent_state)
 SELECT customer_id,'service_booking',id,'razorpay',p_minor,'queued' FROM public.service_bookings WHERE id=p_booking RETURNING id INTO payment;
 INSERT INTO public.service_payment_purposes(payment_id,booking_id,appointment_id,quote_id,purpose)
 VALUES(payment,p_booking,p_appointment,p_quote,p_purpose);
 INSERT INTO public.background_jobs(job_type,payload) VALUES('commerce.payment_intent',jsonb_build_object('paymentId',payment));
 RETURN payment;
END $$;

CREATE FUNCTION public.service_reserve_appointment(p_booking uuid,p_start timestamptz,p_status text,p_deadline timestamptz,
 p_selected uuid DEFAULT NULL,p_exclude uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; s public.services; candidate record; ap uuid; finish timestamptz; period tstzrange;
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking;
 SELECT * INTO s FROM public.services WHERE id=b.service_id AND is_active FOR SHARE;
 IF NOT FOUND OR p_start<=now()+interval '30 minutes' OR p_start>now()+interval '31 days'
  OR ((extract(minute FROM p_start AT TIME ZONE 'Asia/Kolkata')::int%30)<>0) OR extract(second FROM p_start)<>0
  OR extract(hour FROM p_start AT TIME ZONE 'Asia/Kolkata') NOT BETWEEN 7 AND 21 THEN
   RAISE EXCEPTION 'Choose a future appointment from the published times.' USING ERRCODE='TP409';
 END IF;
 finish:=p_start+make_interval(mins=>COALESCE((b.policy_snapshot->>'durationMinutes')::int,s.estimated_duration_mins));
 period:=tstzrange(p_start,finish+make_interval(mins=>COALESCE((b.policy_snapshot->>'bufferMinutes')::int,30)),'[)');
 FOR candidate IN SELECT * FROM public.service_candidates(b.service_id,b.service_pin_code,b.machine_brand,b.machine_class,
   p_start,finish,period,p_exclude) WHERE (p_selected IS NULL OR tech_id=p_selected) LIMIT 12 LOOP
   BEGIN
    PERFORM 1 FROM public.technicians t WHERE t.id=candidate.tech_id FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN CONTINUE; END IF;
    IF NOT EXISTS(SELECT 1 FROM public.service_candidates(b.service_id,b.service_pin_code,b.machine_brand,b.machine_class,
      p_start,finish,period,p_exclude) c WHERE c.tech_id=candidate.tech_id) THEN CONTINUE; END IF;
    INSERT INTO public.service_appointments(booking_id,technician_id,customer_id,starts_at,ends_at,blocked_period,status,expires_at)
    VALUES(p_booking,candidate.tech_id,b.customer_id,p_start,finish,period,p_status,p_deadline) RETURNING id INTO ap;
    RETURN ap;
   EXCEPTION WHEN exclusion_violation THEN
    -- Another confirmed or held range won. Try the next qualified technician.
    NULL;
   END;
 END LOOP;
 RAISE EXCEPTION 'The appointment is no longer available. Refresh times and select again.' USING ERRCODE='TP409';
END $$;

CREATE FUNCTION public.service_offer_appointment(p_booking uuid,p_appointment uuid,p_actor uuid) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; a public.service_appointments; tech_owner uuid; automatic boolean; until_at timestamptz;
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking FOR UPDATE;
 SELECT * INTO a FROM public.service_appointments WHERE id=p_appointment AND booking_id=p_booking FOR UPDATE;
 IF NOT FOUND OR a.status NOT IN ('hold','offered') THEN RAISE EXCEPTION 'This appointment is unavailable.' USING ERRCODE='TP409'; END IF;
 automatic:=COALESCE(b.policy_snapshot->>'assignment','acceptance')='automatic';
 until_at:=LEAST(a.starts_at,now()+make_interval(mins=>COALESCE((b.policy_snapshot->>'offerMinutes')::int,15)));
 UPDATE public.service_appointments SET status=CASE WHEN automatic THEN 'scheduled' ELSE 'offered' END,
  expires_at=CASE WHEN automatic THEN NULL ELSE until_at END WHERE id=a.id;
 INSERT INTO public.booking_assignments(booking_id,technician_id,scheduled_slot_start,status,appointment_id,accepted_at)
 VALUES(b.id,a.technician_id,a.starts_at,CASE WHEN automatic THEN 'scheduled' ELSE 'assigned' END,a.id,CASE WHEN automatic THEN now() END);
 PERFORM public.service_set_state(b.id,CASE WHEN automatic THEN 'scheduled' ELSE 'assigned' END,p_actor);
 IF NOT automatic THEN INSERT INTO public.background_jobs(job_type,payload,run_after)
   VALUES('service.expire_appointment',jsonb_build_object('appointmentId',a.id),until_at); END IF;
 SELECT user_id INTO tech_owner FROM public.technicians WHERE id=a.technician_id;
 PERFORM public.service_notify(b.id,tech_owner,'service.assignment.offered','New service appointment',
   CASE WHEN automatic THEN 'Open your jobs for the confirmed visit.' ELSE 'Open your jobs to review the offer and respond.' END,true);
END $$;

CREATE FUNCTION public.service_create_booking(p_actor uuid,p_key uuid,p jsonb,p_allow_payment boolean,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE response jsonb; s public.services; machine public.service_machines; address jsonb; snapshot jsonb; booking uuid; visit uuid;
 starts timestamptz; due bigint; deadline timestamptz; scope text:='service.booking.create';
 brand text:=p->>'brand'; model_name text:=p->>'model'; class text:=p->>'machineClass';
BEGIN
 response:=public.commerce_begin_command(p_actor,scope,p_key,p);
 IF response IS NOT NULL THEN RETURN response; END IF;
 SELECT * INTO s FROM public.services WHERE id=(p->>'serviceId')::uuid AND is_active FOR SHARE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 address:=public.service_owned_address(p_actor,(p->>'addressId')::uuid);
 IF address IS NULL THEN RETURN NULL; END IF;
 IF p->>'machineId' IS NOT NULL THEN
  SELECT * INTO machine FROM public.service_machines WHERE id=(p->>'machineId')::uuid AND customer_id=p_actor AND archived_at IS NULL;
  IF NOT FOUND THEN RETURN NULL; END IF;
  brand:=machine.brand;model_name:=machine.model;class:=machine.machine_class;
 END IF;
 IF brand IS NULL OR class IS NULL THEN RAISE invalid_parameter_value; END IF;
 snapshot:=public.service_price(s.id,address,class);
 IF snapshot IS NULL OR p->>'priceToken' IS DISTINCT FROM encode(sha256(convert_to((snapshot||jsonb_build_object('policy',s.service_policy,'time',s.estimated_duration_mins))::text,'UTF8')),'hex') THEN
   RAISE EXCEPTION 'The service price or policy changed. Review current appointment charges.' USING ERRCODE='TP409';
 END IF;
 due:=(snapshot->>'dueMinor')::bigint;
 IF due>0 AND NOT p_allow_payment THEN RAISE EXCEPTION 'Online service payment is unavailable.' USING ERRCODE='TP503'; END IF;
 starts:=(p->>'start')::timestamptz;
 deadline:=now()+interval '12 minutes';
 INSERT INTO public.service_bookings(customer_id,service_id,status,machine_id,machine_brand,machine_model,machine_class,issue_summary,
  address_snapshot,service_pin_code,scheduled_start_at,scheduled_end_at,inspection_fee_minor,total_authorized_minor,pricing_snapshot,policy_snapshot)
 VALUES(p_actor,s.id,CASE WHEN due>0 THEN 'awaiting_payment' ELSE 'requested' END,machine.id,brand,model_name,class,p->>'issue',
  address,address->>'pin',starts,starts+make_interval(mins=>s.estimated_duration_mins),
  CASE WHEN snapshot->>'purpose'='inspection' THEN due ELSE 0 END,due,
  snapshot,s.service_policy||jsonb_build_object('durationMinutes',s.estimated_duration_mins,'warrantyDays',s.warranty_days))
 RETURNING id INTO booking;
 visit:=public.service_reserve_appointment(booking,starts,'hold',deadline,NULL,NULL);
 INSERT INTO public.booking_status_history(booking_id,to_status,actor_id) VALUES(booking,CASE WHEN due>0 THEN 'awaiting_payment' ELSE 'requested' END,p_actor);
 IF due>0 THEN
  PERFORM public.service_add_payment(booking,visit,NULL,CASE WHEN snapshot->>'purpose'='fixed' THEN 'fixed' ELSE 'visit' END,due);
  INSERT INTO public.background_jobs(job_type,payload,run_after) VALUES('service.expire_appointment',jsonb_build_object('appointmentId',visit),deadline);
 ELSE PERFORM public.service_offer_appointment(booking,visit,p_actor); END IF;
 PERFORM public.identity_audit(p_actor,'service.booking.created','service_booking',booking,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',booking));
END $$;

CREATE FUNCTION public.service_expire_appointment(p_appointment uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE a public.service_appointments; b public.service_bookings;
BEGIN
 SELECT * INTO a FROM public.service_appointments WHERE id=p_appointment;
 IF NOT FOUND THEN RETURN false; END IF;
 SELECT * INTO b FROM public.service_bookings WHERE id=a.booking_id FOR UPDATE;
 SELECT * INTO a FROM public.service_appointments WHERE id=p_appointment FOR UPDATE;
 IF a.status NOT IN ('hold','offered') OR a.expires_at>clock_timestamp() THEN RETURN false; END IF;
 UPDATE public.service_appointments SET status='expired',expires_at=NULL WHERE id=p_appointment;
 IF a.status='hold' THEN
  UPDATE public.service_payment_purposes SET charge_state='void' WHERE appointment_id=a.id AND charge_state='pending';
 END IF;
 UPDATE public.booking_assignments SET status='reassigned',rejection_reason='Response deadline expired',responded_at=now()
  WHERE appointment_id=p_appointment AND status='assigned';
 PERFORM public.service_set_state(b.id,CASE WHEN a.status='offered' THEN 'exception' ELSE 'cancelled' END,NULL,
   CASE WHEN a.status='offered' THEN 'Technician response expired' ELSE 'Appointment payment hold expired' END);
 RETURN true;
END $$;

CREATE FUNCTION public.service_can_work(p_actor uuid,p_tech uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.technicians t JOIN public.profiles p ON p.id=t.user_id
  LEFT JOIN public.organizations o ON o.id=t.organization_id
  WHERE t.id=p_tech AND t.user_id=p_actor AND t.is_active AND t.verification_status='approved' AND p.account_status='active'
   AND public.identity_has_permission(t.user_id,'bookings.accept')
   AND (t.organization_id IS NULL OR (o.verification_status='approved' AND o.is_active
    AND EXISTS(SELECT 1 FROM public.organization_members m WHERE m.organization_id=t.organization_id AND m.user_id=t.user_id AND m.status='active'))))
$$;

CREATE FUNCTION public.service_booking_action(p_actor uuid,p_booking uuid,p_action text,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; a public.service_appointments; actor_tech boolean; operator boolean;
 next_state text; appointment_state text; assignment_state text; reason text:=p->>'reason'; other uuid; mode text;
BEGIN
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO a FROM public.service_appointments WHERE booking_id=p_booking AND status IN ('hold','offered','scheduled','in_progress')
 ORDER BY created_at DESC,id DESC LIMIT 1 FOR UPDATE;
 actor_tech:=public.service_can_work(p_actor,a.technician_id);
 operator:=public.identity_has_permission(p_actor,'service.operations');
 IF p_actor<>b.customer_id AND NOT actor_tech AND NOT operator THEN RETURN NULL; END IF;
 IF p_action='accept' AND actor_tech AND a.status='offered' AND a.expires_at>clock_timestamp() THEN
  next_state:='scheduled';appointment_state:='scheduled';assignment_state:='accepted';
 ELSIF p_action='decline' AND actor_tech AND a.status='offered' AND a.expires_at>clock_timestamp() THEN
  next_state:='exception';appointment_state:='cancelled';assignment_state:='rejected';
 ELSIF p_action='travel' AND actor_tech AND a.status='scheduled' AND b.status='scheduled'
   AND a.starts_at<now()+interval '2 hours' THEN
  next_state:='en_route';assignment_state:='en_route';
 ELSIF p_action='no-show' AND (operator OR actor_tech OR p_actor=b.customer_id) AND a.status='scheduled'
   AND now()>a.starts_at+interval '15 minutes' AND b.status IN ('scheduled','en_route') THEN
  next_state:='no_show';appointment_state:='no_show';assignment_state:='cancelled';
 ELSIF p_action='cancel' AND (operator OR p_actor=b.customer_id OR actor_tech) AND b.status IN
    ('awaiting_payment','assigned','scheduled','en_route','no_show','exception') THEN
  IF p_actor=b.customer_id AND NOT operator AND a.id IS NOT NULL AND a.status NOT IN ('hold','offered')
    AND now()>=a.starts_at-make_interval(hours=>COALESCE((b.policy_snapshot->>'cancellationHours')::int,24)) THEN
    RAISE EXCEPTION 'The self-service cancellation window has closed. Contact service support.' USING ERRCODE='TP409';
  END IF;
  next_state:=CASE WHEN actor_tech AND NOT operator THEN 'exception' ELSE 'cancelled' END;
  appointment_state:='cancelled';assignment_state:='cancelled';
 ELSIF p_action IN ('reschedule','follow-up') AND (operator OR p_actor=b.customer_id) THEN
  IF p_action='follow-up' AND (NOT operator OR b.status NOT IN ('awaiting_parts','exception','no_show','quote_approved')) THEN
   RAISE EXCEPTION 'This follow-up requires an eligible case and service operations.' USING ERRCODE='TP409';
  END IF;
  IF EXISTS(SELECT 1 FROM public.service_payment_purposes WHERE booking_id=b.id AND purpose='repair' AND charge_state='pending') THEN
   RAISE EXCEPTION 'Resolve the pending repair payment before changing the appointment.' USING ERRCODE='TP409';
  END IF;
  IF p_action='reschedule' AND b.status NOT IN ('assigned','scheduled','no_show','exception') THEN
    RAISE EXCEPTION 'This booking cannot be rescheduled in its current state.' USING ERRCODE='TP409'; END IF;
  IF NOT operator AND (b.reschedule_count>=COALESCE((b.policy_snapshot->>'rescheduleLimit')::int,1)
    OR (a.id IS NOT NULL AND now()>=a.starts_at-make_interval(hours=>COALESCE((b.policy_snapshot->>'cancellationHours')::int,24)))) THEN
    RAISE EXCEPTION 'Contact service support to reschedule this appointment.' USING ERRCODE='TP409';
  END IF;
  IF a.id IS NOT NULL THEN
   UPDATE public.service_appointments SET status='replaced',expires_at=NULL,note=reason WHERE id=a.id;
   UPDATE public.booking_assignments SET status='reassigned',responded_at=now(),rejection_reason=reason WHERE appointment_id=a.id;
  END IF;
  mode:=CASE WHEN operator THEN p->>'technicianId' ELSE NULL END;
  other:=public.service_reserve_appointment(b.id,(p->>'start')::timestamptz,'hold',now()+interval '15 minutes',mode::uuid,a.id);
  UPDATE public.service_bookings x SET scheduled_start_at=y.starts_at,scheduled_end_at=y.ends_at,
   reschedule_count=x.reschedule_count+CASE WHEN p_action='reschedule' THEN 1 ELSE 0 END
   FROM public.service_appointments y WHERE x.id=b.id AND y.id=other;
  PERFORM public.service_offer_appointment(b.id,other,p_actor);
  PERFORM public.identity_audit(p_actor,'service.booking.'||p_action,'service_booking',b.id,p_request,jsonb_build_object('reason',reason));
  RETURN jsonb_build_object('id',b.id,'appointmentId',other);
 ELSE RAISE EXCEPTION 'This action is unavailable in the current service state.' USING ERRCODE='TP409';
 END IF;
 IF appointment_state IS NOT NULL THEN
  UPDATE public.service_appointments SET status=appointment_state,expires_at=NULL,note=reason WHERE id=a.id;
 END IF;
 IF assignment_state IS NOT NULL THEN
  UPDATE public.booking_assignments SET status=assignment_state,responded_at=COALESCE(responded_at,now()),
   accepted_at=CASE WHEN p_action='accept' THEN COALESCE(accepted_at,now()) ELSE accepted_at END,
   rejection_reason=CASE WHEN assignment_state IN ('cancelled','rejected') THEN reason ELSE NULL END WHERE appointment_id=a.id;
 END IF;
 PERFORM public.service_set_state(b.id,next_state,p_actor,reason);
 IF next_state='cancelled' THEN
   UPDATE public.service_payment_purposes SET charge_state='void' WHERE booking_id=b.id AND charge_state='pending';
   PERFORM public.service_refund_cancelled_booking(b.id,p_actor,reason);
 END IF;
 PERFORM public.identity_audit(p_actor,'service.booking.'||p_action,'service_booking',b.id,p_request,jsonb_build_object('reason',reason));
 RETURN jsonb_build_object('id',b.id,'status',next_state);
END $$;

ALTER TABLE public.service_payment_purposes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_payment_purposes FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.service_notify(uuid,uuid,text,text,text,boolean),public.service_set_state(uuid,text,uuid,text),
 public.service_add_payment(uuid,uuid,uuid,text,bigint),public.service_reserve_appointment(uuid,timestamptz,text,timestamptz,uuid,uuid),
 public.service_offer_appointment(uuid,uuid,uuid),public.service_create_booking(uuid,uuid,jsonb,boolean,text),
 public.service_expire_appointment(uuid),public.service_can_work(uuid,uuid),public.service_booking_action(uuid,uuid,text,jsonb,text)
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.service_create_booking(uuid,uuid,jsonb,boolean,text),public.service_booking_action(uuid,uuid,text,jsonb,text) TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.service_expire_appointment(uuid) TO tailorpath_worker;
 END IF;
END $$;
