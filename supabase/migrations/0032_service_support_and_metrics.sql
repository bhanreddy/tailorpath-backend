CREATE INDEX service_support_booking_idx ON public.support_tickets(related_entity_id,id) WHERE related_entity_type='service_booking';
CREATE INDEX service_ticket_messages_idx ON public.ticket_messages(ticket_id,created_at,id);
CREATE INDEX service_booking_metrics_idx ON public.service_bookings(created_at,id) WHERE pricing_snapshot IS NOT NULL;

CREATE FUNCTION public.service_close_refunded_dispute() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE dispute_id uuid; booking_id uuid;
BEGIN
 IF NEW.status<>'processed' OR OLD.status='processed' OR NEW.commerce_key IS NULL OR
  NEW.commerce_key !~ '^service-dispute:[0-9a-f-]{36}$' THEN RETURN NEW; END IF;
 dispute_id:=split_part(NEW.commerce_key,':',2)::uuid;
 UPDATE public.disputes SET status='resolved_refund',resolved_at=now(),resolved_by=NEW.initiated_by
  WHERE id=dispute_id AND entity_type='service_booking' AND status='investigating' RETURNING entity_id INTO booking_id;
 IF booking_id IS NOT NULL THEN
  PERFORM public.service_notify(booking_id,(SELECT customer_id FROM public.service_bookings WHERE id=booking_id),
   'service.dispute.refunded','Service case refund completed','Open your booking to review the outcome.');
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_service_close_refunded_dispute AFTER UPDATE OF status ON public.refunds
 FOR EACH ROW EXECUTE FUNCTION public.service_close_refunded_dispute();

CREATE FUNCTION public.service_create_ticket(p_actor uuid,p_booking uuid,p_key uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE ticket uuid; saved jsonb; scope text:='service.ticket.create'; priority text;
BEGIN
 saved:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('bookingId',p_booking));
 IF saved IS NOT NULL THEN RETURN saved; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.service_bookings WHERE id=p_booking AND customer_id=p_actor AND pricing_snapshot IS NOT NULL) THEN
   RETURN NULL;
 END IF;
 priority:=CASE p->>'category' WHEN 'safety' THEN 'urgent' WHEN 'conduct' THEN 'high' WHEN 'damage' THEN 'high' ELSE 'normal' END;
 INSERT INTO public.support_tickets(user_id,category,subject,priority,related_entity_type,related_entity_id)
 VALUES(p_actor,'service.'||(p->>'category'),p->>'subject',priority,'service_booking',p_booking) RETURNING id INTO ticket;
 INSERT INTO public.ticket_messages(ticket_id,sender_user_id,body) VALUES(ticket,p_actor,p->>'message');
 PERFORM public.identity_audit(p_actor,'service.support.opened','support_ticket',ticket,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',ticket));
END $$;

CREATE FUNCTION public.service_reply_ticket(p_actor uuid,p_ticket uuid,p_key uuid,p jsonb,p_operator boolean,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE ticket public.support_tickets; message uuid; saved jsonb; scope text:='service.ticket.reply'; closing boolean:=COALESCE((p->>'resolve')::boolean,false);
BEGIN
 IF p_operator AND NOT public.identity_has_permission(p_actor,'service.operations') THEN RAISE insufficient_privilege; END IF;
 IF closing AND NOT p_operator THEN RAISE insufficient_privilege; END IF;
 saved:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('ticketId',p_ticket));
 IF saved IS NOT NULL THEN RETURN saved; END IF;
 SELECT * INTO ticket FROM public.support_tickets WHERE id=p_ticket AND related_entity_type='service_booking'
   AND (p_operator OR user_id=p_actor) FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF ticket.status IN ('closed','resolved') THEN RAISE EXCEPTION 'This service ticket is resolved.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.ticket_messages(ticket_id,sender_user_id,body) VALUES(ticket.id,p_actor,p->>'message') RETURNING id INTO message;
 UPDATE public.support_tickets SET status=CASE WHEN closing THEN 'resolved' WHEN p_operator THEN 'waiting_customer' ELSE 'open' END
  WHERE id=p_ticket;
 IF p_operator THEN
  PERFORM public.service_notify(ticket.related_entity_id,ticket.user_id,'service.support.updated','Service support replied','Open the booking to read the support response.');
 END IF;
 PERFORM public.identity_audit(p_actor,CASE WHEN closing THEN 'service.support.resolved' ELSE 'service.support.replied' END,
   'support_ticket',ticket.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',message));
END $$;

CREATE FUNCTION public.service_metrics(p_actor uuid,p_from date,p_to date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE report jsonb; begin_at timestamptz; end_at timestamptz;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'service.operations') THEN RAISE insufficient_privilege; END IF;
 IF p_to<p_from OR p_to-p_from>93 THEN RAISE EXCEPTION 'Select a reporting window of up to 94 days.' USING ERRCODE='22023'; END IF;
 begin_at:=p_from::timestamp AT TIME ZONE 'Asia/Kolkata';
 end_at:=(p_to+1)::timestamp AT TIME ZONE 'Asia/Kolkata';
 WITH cohort AS MATERIALIZED (
  SELECT id,status,customer_id,machine_id FROM public.service_bookings WHERE pricing_snapshot IS NOT NULL AND created_at>=begin_at AND created_at<end_at
 ), booking AS (
  SELECT COUNT(*) AS total,COUNT(*) FILTER(WHERE status='completed') AS completed,
    COUNT(*) FILTER(WHERE status='cancelled') AS cancelled,COUNT(*) FILTER(WHERE status='no_show') AS no_show,
    COUNT(*) FILTER(WHERE status='assigned') AS awaiting_acceptance,
    COUNT(*) FILTER(WHERE status IN ('requested','exception','reassigned')) AS unassigned,
    COUNT(*) FILTER(WHERE EXISTS(SELECT 1 FROM public.booking_status_history h WHERE h.booking_id=cohort.id AND h.to_status='scheduled')) AS confirmed,
    COUNT(*) FILTER(WHERE machine_id IS NOT NULL AND EXISTS(SELECT 1 FROM public.service_bookings b WHERE b.machine_id=cohort.machine_id AND b.status='completed'
      AND b.created_at<begin_at)) AS repeat_visits FROM cohort
 ), visit AS (
   SELECT COUNT(*) AS visits,COUNT(*) FILTER(WHERE a.status='completed') AS closed_visits,
      round(AVG(extract(epoch FROM a.ends_at-a.starts_at)/60) FILTER(WHERE a.status='completed'),1) AS scheduled_minutes
   FROM public.service_appointments a JOIN cohort c ON c.id=a.booking_id
 ), assignment AS (
   SELECT COUNT(*) AS offers,COUNT(*) FILTER(WHERE a.accepted_at IS NOT NULL) AS accepted
   FROM public.booking_assignments a JOIN cohort c ON c.id=a.booking_id WHERE a.appointment_id IS NOT NULL
 ), quotes AS (
   SELECT COUNT(*) AS sent,COUNT(*) FILTER(WHERE q.approved_at IS NOT NULL) AS approved FROM public.service_quotes q JOIN cohort b ON b.id=q.booking_id
   WHERE q.version IS NOT NULL
 ), quality AS (
   SELECT COUNT(r.id) AS ratings,round(AVG(r.rating),2) AS average,COUNT(w.id) AS warranties,
    COUNT(w.id) FILTER(WHERE EXISTS(SELECT 1 FROM public.service_warranty_claims claim WHERE claim.warranty_id=w.id)) AS claimed
   FROM cohort b LEFT JOIN public.service_reviews r ON r.booking_id=b.id LEFT JOIN public.service_warranties w ON w.booking_id=b.id
 ), payment AS (
   SELECT COUNT(DISTINCT x.booking_id) FILTER(WHERE x.charge_state='applied') AS paid_bookings,
    COALESCE(SUM(p.amount_minor) FILTER(WHERE x.charge_state='applied'),0)::text AS gross,
    COALESCE(SUM(p.refunded_minor),0)::text AS refunded,
    COUNT(DISTINCT x.booking_id) FILTER(WHERE p.refunded_minor>0) AS refunded_bookings
   FROM public.service_payment_purposes x JOIN cohort b ON b.id=x.booking_id JOIN public.payments p ON p.id=x.payment_id
 ), earnings AS (
   SELECT COALESCE(SUM(s.net_payout_minor),0)::text AS payable,COALESCE(SUM(s.deductions_minor),0)::text AS deductions
   FROM public.service_settlement_details x JOIN cohort b ON b.id=x.booking_id JOIN public.settlements s ON s.id=x.settlement_id
 )
 SELECT jsonb_build_object('from',p_from,'to',p_to,'bookings',to_jsonb(booking),'visits',to_jsonb(visit),'assignments',to_jsonb(assignment),
   'quotes',to_jsonb(quotes),'quality',to_jsonb(quality),'payment',to_jsonb(payment),'earnings',to_jsonb(earnings))
 INTO report FROM booking CROSS JOIN visit CROSS JOIN assignment CROSS JOIN quotes CROSS JOIN quality CROSS JOIN payment CROSS JOIN earnings;
 RETURN report;
END $$;

REVOKE ALL ON FUNCTION public.service_create_ticket(uuid,uuid,uuid,jsonb,text),public.service_reply_ticket(uuid,uuid,uuid,jsonb,boolean,text),
 public.service_metrics(uuid,date,date),public.service_close_refunded_dispute() FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.service_create_ticket(uuid,uuid,uuid,jsonb,text),public.service_reply_ticket(uuid,uuid,uuid,jsonb,boolean,text),
   public.service_metrics(uuid,date,date) TO tailorpath_api;
  GRANT SELECT ON public.support_tickets,public.ticket_messages TO tailorpath_api;
 END IF;
END $$;
