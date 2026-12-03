ALTER TABLE public.commission_rules
 ADD COLUMN vendor_id uuid REFERENCES public.vendors(id) ON DELETE RESTRICT,
 ADD COLUMN marketplace_product_id uuid REFERENCES public.products(id) ON DELETE RESTRICT,
 ADD COLUMN commerce_base text CHECK(commerce_base IN ('discounted_merchandise_inclusive','discounted_merchandise_ex_tax')),
 ADD COLUMN commerce_tax_bps integer CHECK(commerce_tax_bps BETWEEN 0 AND 10000),
 ADD COLUMN vendor_keeps_shipping boolean;
CREATE INDEX commerce_commission_rule_scope ON public.commission_rules(domain,effective_from DESC,id)
 WHERE is_active AND commerce_base IS NOT NULL;

CREATE TABLE public.commerce_cod_evidence (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), vendor_order_id uuid NOT NULL UNIQUE REFERENCES public.vendor_orders(id),
 amount_minor bigint NOT NULL CHECK(amount_minor>=0), collection_reference text NOT NULL UNIQUE,
 remittance_reference text UNIQUE, collected_by uuid NOT NULL REFERENCES public.profiles(id),
 remitted_by uuid REFERENCES public.profiles(id), collected_at timestamptz NOT NULL DEFAULT now(), remitted_at timestamptz,
 CHECK ((remitted_at IS NULL)=(remittance_reference IS NULL))
);
CREATE TABLE public.commerce_vendor_earnings (
 vendor_order_id uuid PRIMARY KEY REFERENCES public.vendor_orders(id),
 commission_id uuid NOT NULL UNIQUE REFERENCES public.commissions(id),
 gross_minor bigint NOT NULL CHECK(gross_minor>=0), merchandise_refunds_minor bigint NOT NULL CHECK(merchandise_refunds_minor>=0),
 base_minor bigint NOT NULL CHECK(base_minor>=0), fee_minor bigint NOT NULL CHECK(fee_minor>=0),
 tax_minor bigint NOT NULL CHECK(tax_minor>=0), payable_minor bigint NOT NULL CHECK(payable_minor>=0),
 items jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now(),
 CHECK(gross_minor=fee_minor+tax_minor+payable_minor)
);
CREATE TRIGGER trg_commerce_earning_immutable BEFORE UPDATE OR DELETE ON public.commerce_vendor_earnings
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();
CREATE TABLE public.commerce_settlement_approvals (
 settlement_id uuid PRIMARY KEY REFERENCES public.settlements(id),
 vendor_order_id uuid NOT NULL UNIQUE REFERENCES public.vendor_orders(id),
 prepared_by uuid NOT NULL REFERENCES public.profiles(id),
 approved_by uuid REFERENCES public.profiles(id),
 created_at timestamptz NOT NULL DEFAULT now(),approved_at timestamptz,
 CHECK(prepared_by IS DISTINCT FROM approved_by)
);

CREATE FUNCTION public.commerce_store_commission_rule(p_actor uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE saved public.commission_rules;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 IF (p->>'until')::timestamptz <= (p->>'from')::timestamptz THEN
   RAISE EXCEPTION 'Commission dates do not form a valid interval.' USING ERRCODE='TP409';
 END IF;
 INSERT INTO public.commission_rules(domain,category_id,vendor_id,marketplace_product_id,rate_bps,flat_fee_minor,effective_from,
   effective_until,commerce_base,commerce_tax_bps,vendor_keeps_shipping)
 VALUES('marketplace',(p->>'categoryId')::uuid,(p->>'vendorId')::uuid,(p->>'productId')::uuid,(p->>'rateBps')::int,
   (p->>'flatMinor')::bigint,(p->>'from')::timestamptz,(p->>'until')::timestamptz,p->>'base',(p->>'taxBps')::int,
   (p->>'vendorKeepsShipping')::boolean) RETURNING * INTO saved;
 PERFORM public.identity_audit(p_actor,'commerce.commission.configured','commission_rule',saved.id,p_request);
 RETURN to_jsonb(saved)||jsonb_build_object('flat_fee_minor',saved.flat_fee_minor::text);
END $$;

CREATE FUNCTION public.commerce_freeze_commission() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE chosen public.commission_rules; product uuid; category uuid; seller uuid;
BEGIN
 IF NEW.inventory_id IS NULL THEN RETURN NEW; END IF;
 SELECT p.id,p.category_id,vo.vendor_id INTO product,category,seller FROM public.vendor_orders vo
 JOIN public.product_variants pv ON pv.id=NEW.variant_id JOIN public.products p ON p.id=pv.product_id WHERE vo.id=NEW.vendor_order_id;
 SELECT * INTO chosen FROM public.commission_rules c
 WHERE c.domain='marketplace' AND c.is_active AND c.commerce_base IS NOT NULL
  AND (c.vendor_id IS NULL OR c.vendor_id=seller) AND (c.category_id IS NULL OR c.category_id=category)
  AND (c.marketplace_product_id IS NULL OR c.marketplace_product_id=product)
  AND c.effective_from<=now() AND (c.effective_until IS NULL OR c.effective_until>now())
 ORDER BY (c.marketplace_product_id IS NOT NULL) DESC,(c.vendor_id IS NOT NULL) DESC,
   (c.category_id IS NOT NULL) DESC,c.effective_from DESC,c.created_at DESC,c.id DESC LIMIT 1;
 IF FOUND THEN
   NEW.commerce_snapshot:=NEW.commerce_snapshot||jsonb_build_object('commissionRule',jsonb_build_object('id',chosen.id,
     'rateBps',chosen.rate_bps,'flatMinor',chosen.flat_fee_minor::text,'base',chosen.commerce_base,
     'taxBps',chosen.commerce_tax_bps,'vendorKeepsShipping',chosen.vendor_keeps_shipping));
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_commerce_freeze_commission BEFORE INSERT ON public.order_items
 FOR EACH ROW EXECUTE FUNCTION public.commerce_freeze_commission();

CREATE FUNCTION public.commerce_cod_record(p_actor uuid,p_child uuid,p_action text,p_reference text,p_amount bigint,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE parent public.orders; child public.vendor_orders; pay public.payments; entry public.commerce_cod_evidence;
 expected bigint; remitted bigint; complete boolean;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=child.order_id AND checkout_session_id IS NOT NULL AND payment_method='cod' FOR UPDATE;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child FOR UPDATE;
 IF parent.id IS NULL OR child.status<>'delivered' THEN
   RAISE EXCEPTION 'Collection and remittance require a delivered COD vendor order.' USING ERRCODE='TP409';
 END IF;
 SELECT * INTO pay FROM public.payments WHERE source_domain='product_order' AND source_id=parent.id AND provider='cash_on_delivery' FOR UPDATE;
 SELECT COALESCE(SUM(i.line_total_minor),0) INTO expected FROM public.order_items i WHERE i.vendor_order_id=p_child AND i.cancelled_at IS NULL;
 IF p_amount<>expected THEN RAISE EXCEPTION 'COD evidence must match the remaining vendor order amount.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO entry FROM public.commerce_cod_evidence WHERE vendor_order_id=p_child FOR UPDATE;
 IF p_action='collection' THEN
   IF entry.id IS NULL THEN
     INSERT INTO public.commerce_cod_evidence(vendor_order_id,amount_minor,collection_reference,collected_by)
     VALUES(p_child,p_amount,p_reference,p_actor) RETURNING * INTO entry;
     PERFORM public.identity_audit(p_actor,'commerce.cod.collected','vendor_order',p_child,p_request);
   ELSIF entry.collection_reference<>p_reference THEN
     RAISE EXCEPTION 'A different collection reference is already recorded.' USING ERRCODE='TP409';
   END IF;
 ELSIF p_action='remittance' THEN
   IF entry.id IS NULL OR entry.collected_by=p_actor THEN
     RAISE EXCEPTION 'Remittance requires collection evidence and a second finance operator.' USING ERRCODE='TP409';
   END IF;
   IF entry.remitted_at IS NULL THEN
     UPDATE public.commerce_cod_evidence SET remitted_at=now(),remittance_reference=p_reference,remitted_by=p_actor
      WHERE id=entry.id RETURNING * INTO entry;
     PERFORM public.commerce_post_ledger('capture',entry.id,p_amount,'escrow_holding','customer_receivable',parent.user_id,NULL);
     PERFORM public.identity_audit(p_actor,'commerce.cod.remitted','vendor_order',p_child,p_request);
   ELSIF entry.remittance_reference<>p_reference THEN
     RAISE EXCEPTION 'A different remittance reference is already recorded.' USING ERRCODE='TP409';
   END IF;
 ELSE RAISE invalid_parameter_value;
 END IF;
 SELECT COALESCE(SUM(e.amount_minor) FILTER(WHERE e.remitted_at IS NOT NULL),0),
   bool_and(v.status='cancelled' OR e.remitted_at IS NOT NULL)
 INTO remitted,complete FROM public.vendor_orders v LEFT JOIN public.commerce_cod_evidence e ON e.vendor_order_id=v.id WHERE v.order_id=parent.id;
 UPDATE public.payments SET cod_collected_minor=(SELECT COALESCE(SUM(e.amount_minor),0) FROM public.commerce_cod_evidence e
   JOIN public.vendor_orders v ON v.id=e.vendor_order_id WHERE v.order_id=parent.id),
   status=CASE WHEN complete THEN 'captured' ELSE 'pending' END,captured_at=CASE WHEN complete THEN COALESCE(captured_at,now()) END
 WHERE id=pay.id;
 RETURN jsonb_build_object('id',entry.id,'status',CASE WHEN entry.remitted_at IS NULL THEN 'remittance_pending' ELSE 'remitted' END,
   'remittedMinor',remitted::text);
END $$;

CREATE FUNCTION public.commerce_prepare_settlement(p_actor uuid,p_child uuid,p_reason text,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE parent public.orders; child public.vendor_orders; partner_org uuid; item public.order_items; rule jsonb; details jsonb:='[]';
 gross bigint:=0; fee bigint:=0; tax bigint:=0; base bigint:=0; all_refunds bigint:=0; line_gross bigint; line_fee bigint;
 line_tax bigint; line_base bigint; line_refund bigint; line_shipping bigint; earnings public.commerce_vendor_earnings;
 settlement public.settlements; commission uuid; transaction_id uuid; source_reference uuid;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=child.order_id AND checkout_session_id IS NOT NULL FOR UPDATE;
 SELECT * INTO child FROM public.vendor_orders WHERE id=p_child FOR UPDATE;
 SELECT s.* INTO settlement FROM public.settlements s JOIN public.commerce_settlement_approvals a ON a.settlement_id=s.id
  WHERE a.vendor_order_id=p_child;
 IF FOUND THEN RETURN jsonb_build_object('id',settlement.id,'status',settlement.status); END IF;
 IF parent.id IS NULL OR child.status<>'delivered' OR child.delivered_at IS NULL
  OR (parent.payment_method='online' AND NOT EXISTS(SELECT 1 FROM public.commerce_captures WHERE order_id=parent.id AND applied))
  OR (parent.payment_method='cod' AND NOT EXISTS(SELECT 1 FROM public.commerce_cod_evidence WHERE vendor_order_id=p_child AND remitted_at IS NOT NULL))
  OR EXISTS(SELECT 1 FROM public.return_requests WHERE vendor_order_id=p_child AND status NOT IN ('rejected','resolved'))
  OR EXISTS(SELECT 1 FROM public.disputes WHERE ((entity_type='order' AND entity_id=parent.id) OR (entity_type='vendor_order' AND entity_id=p_child))
    AND status IN ('open','investigating'))
  OR EXISTS(SELECT 1 FROM public.payment_reconciliation_records r JOIN public.payments p ON p.id=r.payment_id
    WHERE p.source_domain='product_order' AND p.source_id=parent.id AND r.status='discrepancy')
  OR EXISTS(SELECT 1 FROM public.refunds r JOIN public.order_items i ON i.id=r.order_item_id
    WHERE i.vendor_order_id=p_child AND r.status IN ('initiated','processing','failed'))
 THEN RAISE EXCEPTION 'Fulfillment, payment, returns or reconciliation still require review.' USING ERRCODE='TP409'; END IF;
 SELECT organization_id INTO partner_org FROM public.vendors WHERE id=child.vendor_id;
 FOR item IN SELECT * FROM public.order_items WHERE vendor_order_id=p_child AND cancelled_at IS NULL ORDER BY id LOOP
   rule:=item.commerce_snapshot->'commissionRule';
   IF rule IS NULL OR child.delivered_at+make_interval(days=>COALESCE((item.commerce_snapshot->>'return_days')::int,0))>=now() THEN
     RAISE EXCEPTION 'Every line needs a frozen commission policy and a closed return window.' USING ERRCODE='TP409';
   END IF;
   SELECT COALESCE(SUM(amount_minor),0) INTO line_refund FROM public.refunds WHERE order_item_id=item.id AND status='processed';
   line_gross:=GREATEST(0,(item.commerce_snapshot->>'subtotalMinor')::bigint-(item.commerce_snapshot->>'discountMinor')::bigint-line_refund);
   line_shipping:=CASE WHEN (rule->>'vendorKeepsShipping')::boolean THEN (item.commerce_snapshot->>'shippingMinor')::bigint ELSE 0 END;
   line_base:=CASE rule->>'base' WHEN 'discounted_merchandise_ex_tax' THEN round(line_gross::numeric*10000/(10000+item.tax_rate_bps))::bigint ELSE line_gross END;
   line_fee:=CASE WHEN line_base>0 THEN round(line_base::numeric*(rule->>'rateBps')::int/10000)::bigint+(rule->>'flatMinor')::bigint ELSE 0 END;
   line_tax:=round(line_fee::numeric*(rule->>'taxBps')::int/10000)::bigint;
   IF line_fee+line_tax>line_gross+line_shipping THEN
     RAISE EXCEPTION 'Commission and tax exceed proceeds for a settlement line.' USING ERRCODE='TP409';
   END IF;
   gross:=gross+line_gross+line_shipping; fee:=fee+line_fee; tax:=tax+line_tax; base:=base+line_base; all_refunds:=all_refunds+line_refund;
   details:=details||jsonb_build_array(jsonb_build_object('itemId',item.id,'rule',rule,'baseMinor',line_base::text,'refundMinor',line_refund::text,
     'grossMinor',(line_gross+line_shipping)::text,'feeMinor',line_fee::text,'taxMinor',line_tax::text));
 END LOOP;
 IF jsonb_array_length(details)=0 THEN RAISE EXCEPTION 'There are no eligible delivered lines.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.commissions(source_type,source_id,gross_amount_minor,commission_minor,tax_on_commission_minor,net_partner_minor)
 VALUES('vendor_order',p_child,gross,fee,tax,gross-fee-tax) RETURNING id INTO commission;
 INSERT INTO public.commerce_vendor_earnings(vendor_order_id,commission_id,gross_minor,merchandise_refunds_minor,base_minor,fee_minor,tax_minor,payable_minor,items)
 VALUES(p_child,commission,gross,all_refunds,base,fee,tax,gross-fee-tax,details) RETURNING * INTO earnings;
 IF gross>0 THEN
   INSERT INTO public.commerce_ledger_transactions(kind,reference_id) VALUES('commission',commission) RETURNING id INTO transaction_id;
   source_reference:=commission;
   INSERT INTO public.financial_ledger_entries(entry_group_id,account_type,direction,amount_minor,reference_type,reference_id,description,owner_organization_id)
   SELECT transaction_id,l.account,l.direction,l.amount,'commerce.commission',source_reference,'Delivered vendor earnings',partner_org
   FROM (VALUES('customer_receivable','debit',gross),('vendor_payable','credit',earnings.payable_minor),
      ('platform_commission','credit',fee),('tax_payable','credit',tax)) l(account,direction,amount) WHERE l.amount>0;
 END IF;
 INSERT INTO public.settlements(partner_type,partner_organization_id,gross_minor,deductions_minor,net_payout_minor)
 VALUES('vendor',partner_org,gross,fee+tax,earnings.payable_minor) RETURNING * INTO settlement;
 INSERT INTO public.settlement_items(settlement_id,commission_id,amount_minor) VALUES(settlement.id,commission,earnings.payable_minor);
 INSERT INTO public.commerce_settlement_approvals(settlement_id,vendor_order_id,prepared_by) VALUES(settlement.id,p_child,p_actor);
 PERFORM public.identity_audit(p_actor,'commerce.settlement.prepared','settlement',settlement.id,p_request,jsonb_build_object('reason',p_reason));
 RETURN jsonb_build_object('id',settlement.id,'status',settlement.status,'payableMinor',earnings.payable_minor::text);
END $$;

CREATE FUNCTION public.commerce_approve_settlement(p_actor uuid,p_settlement uuid,p_reason text,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE approval public.commerce_settlement_approvals; settlement public.settlements;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'commerce.finance') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO approval FROM public.commerce_settlement_approvals WHERE settlement_id=p_settlement FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF approval.prepared_by=p_actor THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO settlement FROM public.settlements WHERE id=p_settlement FOR UPDATE;
 IF settlement.status='pending' THEN
   UPDATE public.settlements SET status='approved' WHERE id=p_settlement RETURNING * INTO settlement;
   UPDATE public.commerce_settlement_approvals SET approved_by=p_actor,approved_at=now() WHERE settlement_id=p_settlement;
   PERFORM public.identity_audit(p_actor,'commerce.settlement.approved','settlement',p_settlement,p_request,jsonb_build_object('reason',p_reason));
   INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
    SELECT o.owner_user_id,'order','Settlement approved','Open your seller workspace to view the statement.',
      '/identity/vendor/orders',jsonb_build_object('settlementId',p_settlement)
    FROM public.organizations o WHERE o.id=settlement.partner_organization_id;
 END IF;
 RETURN jsonb_build_object('id',p_settlement,'status',settlement.status);
END $$;

ALTER TABLE public.commerce_cod_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commerce_vendor_earnings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commerce_settlement_approvals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.commerce_cod_evidence,public.commerce_vendor_earnings,public.commerce_settlement_approvals,public.commission_rules
 FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.commerce_freeze_commission(),public.commerce_store_commission_rule(uuid,jsonb,text),
 public.commerce_cod_record(uuid,uuid,text,text,bigint,text),public.commerce_prepare_settlement(uuid,uuid,text,text),
 public.commerce_approve_settlement(uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT SELECT ON public.commerce_vendor_earnings,public.commerce_settlement_approvals,public.commerce_cod_evidence,
     public.commission_rules,public.settlements TO tailorpath_api;
   GRANT EXECUTE ON FUNCTION public.commerce_store_commission_rule(uuid,jsonb,text),public.commerce_cod_record(uuid,uuid,text,text,bigint,text),
     public.commerce_prepare_settlement(uuid,uuid,text,text),public.commerce_approve_settlement(uuid,uuid,text,text) TO tailorpath_api;
 END IF;
END $$;
