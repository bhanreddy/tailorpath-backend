ALTER TABLE public.commission_rules ADD COLUMN service_category_id uuid REFERENCES public.service_categories(id),
 ADD COLUMN service_technician_id uuid REFERENCES public.technicians(id),
 ADD COLUMN service_business_id uuid REFERENCES public.organizations(id),
 ADD COLUMN service_terms jsonb;
ALTER TABLE public.service_work_orders ADD COLUMN commission_snapshot jsonb;
CREATE TABLE public.service_settlement_details (
 settlement_id uuid PRIMARY KEY REFERENCES public.settlements(id),booking_id uuid NOT NULL UNIQUE REFERENCES public.service_bookings(id),
 technician_id uuid NOT NULL REFERENCES public.technicians(id),prepared_by uuid NOT NULL REFERENCES public.profiles(id),
 approved_by uuid REFERENCES public.profiles(id),approved_at timestamptz,terms jsonb NOT NULL,created_at timestamptz NOT NULL DEFAULT now(),
 CHECK (prepared_by IS DISTINCT FROM approved_by)
);
ALTER TABLE public.service_settlement_details ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_settlement_details FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.service_set_commission(p_actor uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE rid uuid;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'service.finance') THEN RAISE insufficient_privilege; END IF;
 IF (p->>'until')::timestamptz<=(p->>'from')::timestamptz THEN RAISE invalid_parameter_value; END IF;
 INSERT INTO public.commission_rules(domain,service_category_id,service_technician_id,service_business_id,rate_bps,flat_fee_minor,
   effective_from,effective_until,service_terms)
 VALUES('service',(p->>'categoryId')::uuid,(p->>'technicianId')::uuid,(p->>'organizationId')::uuid,(p->>'rateBps')::int,
   (p->>'flatMinor')::bigint,(p->>'from')::timestamptz,(p->>'until')::timestamptz,
   jsonb_build_object('taxBps',(p->>'taxBps')::int,'holdDays',(p->>'holdDays')::int,'excludeParts',(p->>'excludeParts')::boolean))
 RETURNING id INTO rid;
 PERFORM public.identity_audit(p_actor,'service.commission.configured','commission_rule',rid,p_request);
 RETURN jsonb_build_object('id',rid);
END $$;

CREATE FUNCTION public.service_freeze_commission() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 SELECT jsonb_build_object('id',c.id,'rateBps',c.rate_bps,'flatMinor',c.flat_fee_minor::text,'terms',c.service_terms)
 INTO NEW.commission_snapshot FROM public.service_bookings b JOIN public.services s ON s.id=b.service_id
 JOIN public.technicians t ON t.id=NEW.technician_id JOIN public.commission_rules c ON c.domain='service' AND c.is_active
 WHERE b.id=NEW.booking_id AND c.service_terms IS NOT NULL AND c.effective_from<=now()
  AND (c.effective_until IS NULL OR c.effective_until>now())
  AND (c.service_category_id IS NULL OR c.service_category_id=s.category_id)
  AND (c.service_technician_id IS NULL OR c.service_technician_id=t.id)
  AND (c.service_business_id IS NULL OR c.service_business_id=t.organization_id)
 ORDER BY (c.service_technician_id IS NOT NULL) DESC,(c.service_business_id IS NOT NULL) DESC,
  (c.service_category_id IS NOT NULL) DESC,c.effective_from DESC,c.id DESC LIMIT 1;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_service_freeze_commission BEFORE INSERT ON public.service_work_orders
 FOR EACH ROW EXECUTE FUNCTION public.service_freeze_commission();

CREATE FUNCTION public.service_prepare_settlement(p_actor uuid,p_booking uuid,p_reason text,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b public.service_bookings; work public.service_work_orders; t public.technicians; snapshot jsonb; source uuid; destination uuid;
 journal uuid; gross bigint; refunds bigint; parts bigint; base bigint; fee bigint; tax bigint; payable bigint;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'service.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO b FROM public.service_bookings WHERE id=p_booking AND pricing_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO work FROM public.service_work_orders WHERE booking_id=b.id;
 SELECT settlement_id INTO destination FROM public.service_settlement_details WHERE booking_id=b.id;
 IF FOUND THEN RETURN jsonb_build_object('id',destination); END IF;
 snapshot:=work.commission_snapshot;
 IF b.status<>'completed' OR work.status IS DISTINCT FROM 'completed' OR snapshot IS NULL
  OR work.completed_at+make_interval(days=>(snapshot#>>'{terms,holdDays}')::int)>now()
  OR EXISTS(SELECT 1 FROM public.disputes d WHERE d.entity_type='service_booking' AND d.entity_id=b.id AND d.status IN ('open','investigating'))
  OR EXISTS(SELECT 1 FROM public.service_warranty_claims claim JOIN public.service_warranties w ON w.id=claim.warranty_id
    WHERE w.booking_id=b.id AND claim.status IN ('requested','approved','scheduled'))
  OR EXISTS(SELECT 1 FROM public.service_payment_purposes l WHERE l.booking_id=b.id AND l.charge_state IN ('pending','reconciliation'))
  OR EXISTS(SELECT 1 FROM public.payments p JOIN public.refunds r ON r.payment_id=p.id
    WHERE p.source_domain='service_booking' AND p.source_id=b.id AND r.status IN ('initiated','processing','failed')) THEN
   RAISE EXCEPTION 'Payment, work, warranty, refunds or commission policy still require review.' USING ERRCODE='TP409';
 END IF;
 SELECT * INTO t FROM public.technicians WHERE id=work.technician_id;
 IF p_actor IN (b.customer_id,t.user_id) OR EXISTS(SELECT 1 FROM public.organization_members m
   WHERE m.organization_id=t.organization_id AND m.user_id=p_actor AND m.status='active') THEN RAISE insufficient_privilege; END IF;
 SELECT COALESCE(SUM(p.amount_minor),0),COALESCE(SUM(p.refunded_minor),0) INTO gross,refunds FROM public.service_payment_purposes l
 JOIN public.payments p ON p.id=l.payment_id WHERE l.booking_id=b.id AND l.charge_state='applied';
 gross:=gross-refunds;
 SELECT COALESCE((SELECT parts_total_minor FROM public.service_quotes WHERE id=work.quote_id),0) INTO parts;
 base:=GREATEST(0,gross-CASE WHEN (snapshot#>>'{terms,excludeParts}')::boolean THEN parts ELSE 0 END);
 fee:=CASE WHEN base>0 THEN round(base::numeric*(snapshot->>'rateBps')::int/10000)::bigint+(snapshot->>'flatMinor')::bigint ELSE 0 END;
 tax:=round(fee::numeric*(snapshot#>>'{terms,taxBps}')::int/10000)::bigint;
 payable:=gross-fee-tax;
 IF payable<0 THEN RAISE EXCEPTION 'Commission and tax exceed collected service proceeds.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.commissions(rule_id,source_type,source_id,gross_amount_minor,commission_minor,tax_on_commission_minor,net_partner_minor)
 VALUES((snapshot->>'id')::uuid,'service_booking',b.id,gross,fee,tax,payable) RETURNING id INTO source;
 IF gross>0 THEN
  INSERT INTO public.commerce_ledger_transactions(kind,reference_id) VALUES('commission',source) RETURNING id INTO journal;
  INSERT INTO public.financial_ledger_entries(entry_group_id,account_type,direction,amount_minor,reference_type,reference_id,description,owner_user_id,owner_organization_id)
  SELECT journal,m.account,m.direction,m.amount,'service.commission',source,'Service earnings allocation',t.user_id,t.organization_id
  FROM (VALUES('customer_receivable','debit',gross),('technician_payable','credit',payable),('platform_commission','credit',fee),('tax_payable','credit',tax))
   m(account,direction,amount) WHERE m.amount>0;
 END IF;
 INSERT INTO public.settlements(partner_type,partner_organization_id,partner_user_id,gross_minor,deductions_minor,net_payout_minor)
  VALUES('technician',t.organization_id,t.user_id,gross,fee+tax,payable) RETURNING id INTO destination;
 INSERT INTO public.settlement_items(settlement_id,commission_id,amount_minor) VALUES(destination,source,payable);
 INSERT INTO public.service_settlement_details(settlement_id,booking_id,technician_id,prepared_by,terms)
 VALUES(destination,b.id,t.id,p_actor,snapshot||jsonb_build_object('baseMinor',base::text,'partsMinor',parts::text,'refundMinor',refunds::text));
 PERFORM public.identity_audit(p_actor,'service.settlement.prepared','settlement',destination,p_request,jsonb_build_object('reason',p_reason));
 RETURN jsonb_build_object('id',destination,'payableMinor',payable::text);
END $$;

CREATE FUNCTION public.service_approve_settlement(p_actor uuid,p_settlement uuid,p_reason text,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE details public.service_settlement_details; s public.settlements;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'service.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO details FROM public.service_settlement_details WHERE settlement_id=p_settlement FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF details.prepared_by=p_actor OR EXISTS(SELECT 1 FROM public.service_bookings b CROSS JOIN public.settlements payout
   WHERE b.id=details.booking_id AND payout.id=p_settlement AND p_actor IN (b.customer_id,payout.partner_user_id))
   OR EXISTS(SELECT 1 FROM public.settlements payout JOIN public.organization_members m ON m.organization_id=payout.partner_organization_id
      WHERE payout.id=p_settlement AND m.user_id=p_actor AND m.status='active') THEN RAISE insufficient_privilege; END IF;
 IF EXISTS(SELECT 1 FROM public.disputes d WHERE d.entity_type='service_booking' AND d.entity_id=details.booking_id AND d.status IN ('open','investigating'))
   OR EXISTS(SELECT 1 FROM public.payments p JOIN public.refunds r ON r.payment_id=p.id WHERE p.source_domain='service_booking'
    AND p.source_id=details.booking_id AND (r.status IN ('initiated','processing','failed')
      OR (r.status='processed' AND r.processed_at>details.created_at))) THEN
  RAISE EXCEPTION 'A financial or service exception requires the statement to be reviewed.' USING ERRCODE='TP409';
 END IF;
 UPDATE public.settlements SET status='approved' WHERE id=p_settlement AND status='pending' RETURNING * INTO s;
 IF FOUND THEN
   UPDATE public.service_settlement_details SET approved_by=p_actor,approved_at=now() WHERE settlement_id=p_settlement;
   PERFORM public.identity_audit(p_actor,'service.settlement.approved','settlement',p_settlement,p_request,jsonb_build_object('reason',p_reason));
   PERFORM public.service_notify(details.booking_id,s.partner_user_id,'service.settlement.approved','Technician earnings approved','Open the technician workspace to review the settlement statement.',true);
 END IF;
 RETURN jsonb_build_object('id',p_settlement,'status',(SELECT status FROM public.settlements WHERE id=p_settlement));
END $$;

CREATE FUNCTION public.service_resolve_dispute(p_actor uuid,p_id uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE d public.disputes; b public.service_bookings; prior text; next_state text; target uuid; amount bigint;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'service.operations') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO d FROM public.disputes WHERE id=p_id AND entity_type='service_booking';
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO b FROM public.service_bookings WHERE id=d.entity_id FOR UPDATE;
 SELECT * INTO d FROM public.disputes WHERE id=p_id FOR UPDATE;
 SELECT prior_status INTO prior FROM public.service_dispute_context WHERE dispute_id=p_id;
 IF d.status NOT IN ('open','investigating') OR prior IS NULL THEN RAISE EXCEPTION 'The case has already been resolved.' USING ERRCODE='TP409'; END IF;
 CASE p->>'action'
  WHEN 'investigate' THEN next_state:='investigating';
  WHEN 'resolve' THEN
   IF EXISTS(SELECT 1 FROM public.refunds WHERE commerce_key='service-dispute:'||d.id AND status IN ('initiated','processing')) THEN
    RAISE EXCEPTION 'Wait for the outstanding refund decision before closing this case.' USING ERRCODE='TP409'; END IF;
   next_state:='resolved_no_refund';PERFORM public.service_set_state(b.id,prior,p_actor,p->>'reason');
   UPDATE public.settlements payout SET status=CASE WHEN details.approved_at IS NOT NULL THEN 'approved' ELSE 'pending' END
    FROM public.service_settlement_details details WHERE details.booking_id=b.id AND payout.id=details.settlement_id AND payout.status='on_hold'
    AND NOT EXISTS(SELECT 1 FROM public.refunds r JOIN public.payments p ON p.id=r.payment_id WHERE p.source_domain='service_booking' AND p.source_id=b.id
      AND (r.status IN ('initiated','processing','failed') OR (r.status='processed' AND r.processed_at>details.created_at)));
  WHEN 'refund' THEN
   IF NOT public.identity_has_permission(p_actor,'service.finance') THEN RAISE insufficient_privilege; END IF;
   SELECT l.payment_id INTO target FROM public.service_payment_purposes l WHERE l.booking_id=b.id AND l.payment_id=(p->>'paymentId')::uuid
    AND l.charge_state='applied';
   amount:=(p->>'refundMinor')::bigint;
   IF target IS NULL OR amount<=0 THEN RAISE invalid_parameter_value; END IF;
   PERFORM public.commerce_open_refund(target,'service-dispute:'||d.id,amount,p->>'reason',p_actor,NULL,NULL);
   next_state:='investigating';
  ELSE RAISE invalid_parameter_value;
 END CASE;
 UPDATE public.disputes SET status=next_state,resolution_notes=p->>'reason',
  resolved_by=CASE WHEN next_state='resolved_no_refund' THEN p_actor END,resolved_at=CASE WHEN next_state='resolved_no_refund' THEN now() END WHERE id=d.id;
 PERFORM public.identity_audit(p_actor,'service.dispute.'||(p->>'action'),'dispute',d.id,p_request);
 PERFORM public.service_notify(b.id,b.customer_id,'service.dispute.updated','Service case updated','Open your booking for the latest case status.');
 RETURN jsonb_build_object('id',d.id,'status',next_state);
END $$;

CREATE FUNCTION public.service_recover_expiry() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT pg_try_advisory_xact_lock(72005305) THEN RETURN; END IF;
 INSERT INTO public.background_jobs(job_type,payload)
 SELECT 'service.expire_appointment',jsonb_build_object('appointmentId',a.id) FROM public.service_appointments a
 WHERE a.status IN ('hold','offered') AND a.expires_at<=now() AND NOT EXISTS(
  SELECT 1 FROM public.background_jobs j WHERE j.job_type='service.expire_appointment' AND j.status IN ('queued','running','retry')
  AND j.payload->>'appointmentId'=a.id::text) ORDER BY a.expires_at,a.id LIMIT 25;
 INSERT INTO public.background_jobs(job_type,payload)
 SELECT 'service.expire_quote_payment',jsonb_build_object('quoteId',p.quote_id) FROM public.service_payment_purposes p
 WHERE p.purpose='repair' AND p.charge_state='pending' AND p.expires_at<=now() AND NOT EXISTS(
  SELECT 1 FROM public.background_jobs j WHERE j.job_type='service.expire_quote_payment' AND j.status IN ('queued','running','retry')
  AND j.payload->>'quoteId'=p.quote_id::text) ORDER BY p.expires_at,p.quote_id LIMIT 25;
END $$;

REVOKE ALL ON FUNCTION public.service_set_commission(uuid,jsonb,text),public.service_freeze_commission(),
 public.service_prepare_settlement(uuid,uuid,text,text),public.service_approve_settlement(uuid,uuid,text,text),
 public.service_resolve_dispute(uuid,uuid,jsonb,text),public.service_recover_expiry() FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.service_set_commission(uuid,jsonb,text),public.service_prepare_settlement(uuid,uuid,text,text),
   public.service_approve_settlement(uuid,uuid,text,text),public.service_resolve_dispute(uuid,uuid,jsonb,text) TO tailorpath_api;
  GRANT SELECT ON public.service_settlement_details,public.settlements,public.disputes TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.service_recover_expiry() TO tailorpath_worker;
 END IF;
END $$;
