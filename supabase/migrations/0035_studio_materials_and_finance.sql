ALTER TABLE public.tailor_inventory ADD COLUMN reserved_qty numeric(12,3) NOT NULL DEFAULT 0,
 ADD CONSTRAINT studio_stock_reserved CHECK(reserved_qty BETWEEN 0 AND qty_on_hand);
ALTER TABLE public.tailor_inventory_movements DROP CONSTRAINT tailor_inventory_movements_movement_type_check;
ALTER TABLE public.tailor_inventory_movements ADD CHECK(movement_type IN ('purchase','consume_order','adjustment','wastage','reserve','release','return'));
ALTER TABLE public.tailor_inventory_movements ADD COLUMN garment_id uuid REFERENCES public.tailoring_order_items(id),ADD COLUMN cost_minor bigint,
 ADD COLUMN recorded_by uuid REFERENCES public.profiles(id);
CREATE INDEX studio_stock_items ON public.tailor_inventory(tailor_business_id,id);

CREATE TABLE public.studio_material_allocations (
 garment_id uuid NOT NULL REFERENCES public.tailoring_order_items(id),stock_id uuid NOT NULL REFERENCES public.tailor_inventory(id),
 qty numeric(12,3) NOT NULL CHECK(qty>0),PRIMARY KEY(garment_id,stock_id)
);
CREATE TABLE public.studio_customer_materials (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),order_id uuid NOT NULL REFERENCES public.tailoring_orders(id),
 name text NOT NULL,unit text NOT NULL,condition text NOT NULL,received numeric(12,3) NOT NULL CHECK(received>0),
 reserved numeric(12,3) NOT NULL DEFAULT 0,used numeric(12,3) NOT NULL DEFAULT 0,returned numeric(12,3) NOT NULL DEFAULT 0,
 CHECK(reserved>=0 AND used>=0 AND returned>=0 AND received>=reserved+used+returned)
);
CREATE INDEX studio_customer_material_order ON public.studio_customer_materials(order_id,id);
CREATE TABLE public.studio_custody_allocations (
 garment_id uuid NOT NULL REFERENCES public.tailoring_order_items(id),material_id uuid NOT NULL REFERENCES public.studio_customer_materials(id),
 qty numeric(12,3) NOT NULL CHECK(qty>0),PRIMARY KEY(garment_id,material_id)
);
CREATE TABLE public.studio_material_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),material_id uuid NOT NULL REFERENCES public.studio_customer_materials(id),
 garment_id uuid REFERENCES public.tailoring_order_items(id),actor_id uuid REFERENCES public.profiles(id),
 operation text NOT NULL,qty numeric(12,3) NOT NULL CHECK(qty>0),reason text,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.studio_procurement_receipts (
 order_item_id uuid PRIMARY KEY REFERENCES public.order_items(id),business_id uuid NOT NULL REFERENCES public.tailor_businesses(id),
 stock_id uuid NOT NULL REFERENCES public.tailor_inventory(id),quantity numeric(12,3) NOT NULL CHECK(quantity>0),cost_minor bigint NOT NULL CHECK(cost_minor>=0),
 actor_id uuid REFERENCES public.profiles(id),created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.studio_receipts (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),order_id uuid NOT NULL REFERENCES public.tailoring_orders(id),amount_minor bigint NOT NULL CHECK(amount_minor>0),
 method text NOT NULL CHECK(method IN ('cash','upi','bank','other')),external_reference text,recorded_by uuid REFERENCES public.profiles(id),
 recorded_at timestamptz NOT NULL DEFAULT now(),reversed_by uuid REFERENCES public.profiles(id),reversed_at timestamptz, reversal_reason text,
 CHECK((reversed_at IS NULL)=(reversed_by IS NULL))
);
CREATE INDEX studio_receipts_order ON public.studio_receipts(order_id,id);
CREATE UNIQUE INDEX studio_receipts_external_reference ON public.studio_receipts(order_id,method,lower(external_reference))
 WHERE external_reference IS NOT NULL;
ALTER TABLE public.commerce_ledger_transactions DROP CONSTRAINT commerce_ledger_transactions_kind_check;
ALTER TABLE public.commerce_ledger_transactions ADD CHECK(kind IN ('capture','refund','commission','settlement','studio_receipt','studio_reversal'));
ALTER TABLE public.financial_ledger_entries DROP CONSTRAINT financial_ledger_entries_account_type_check;
ALTER TABLE public.financial_ledger_entries ADD CHECK(account_type IN ('customer_receivable','escrow_holding','vendor_payable','technician_payable',
 'creator_payable','platform_commission','tax_payable','gateway_fee','refund_clearing','studio_cash','studio_bank'));
ALTER TABLE public.business_expenses ADD COLUMN order_id uuid REFERENCES public.tailoring_orders(id),ADD COLUMN paid boolean NOT NULL DEFAULT false,
 ADD COLUMN archived_at timestamptz;
CREATE INDEX studio_expense_scope ON public.business_expenses(tailor_business_id,expense_date,id);

CREATE FUNCTION public.studio_stock_create(p_actor uuid,p_org uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; rid uuid;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.inventory');
 IF business IS NULL THEN RAISE EXCEPTION 'Set up your Studio business first.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.tailor_inventory(tailor_business_id,item_name,category,unit,reorder_level)
 VALUES(business,p->>'name',p->>'category',p->>'unit',(p->>'reorder')::numeric) RETURNING id INTO rid;
 PERFORM public.identity_audit(p_actor,'studio.inventory.created','tailor_inventory',rid,p_request);
 RETURN jsonb_build_object('id',rid);
END $$;

CREATE FUNCTION public.studio_stock_move(p_actor uuid,p_org uuid,p_id uuid,p_key uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; stock public.tailor_inventory; method text:=p->>'operation'; qty numeric:=(p->>'quantity')::numeric;
 unit_minor bigint:=(p->>'unitMinor')::bigint; g uuid:=(p->>'garmentId')::uuid; order_ref uuid:=(p->>'orderId')::uuid; available numeric;
 delta numeric; reserve_delta numeric:=0; cost bigint; alloc numeric; cached jsonb; scope text; entry uuid;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.inventory');scope:='studio.stock:'||p_org;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('stockId',p_id));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 IF qty IS NULL OR qty<=0 OR scale(qty)>3 THEN RAISE invalid_parameter_value; END IF;
 IF (g IS NULL)<>(order_ref IS NULL) THEN RAISE invalid_parameter_value; END IF;
 IF g IS NOT NULL THEN
   PERFORM 1 FROM public.tailoring_orders WHERE id=order_ref AND tailor_business_id=business AND confirmed_at IS NOT NULL
      AND status NOT IN ('delivered','cancelled') FOR UPDATE;
   IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.tailoring_order_items WHERE id=g AND tailoring_order_id=order_ref AND item_status NOT IN ('delivered','cancelled'))
    THEN RETURN NULL; END IF;
 END IF;
 SELECT * INTO stock FROM public.tailor_inventory WHERE id=p_id AND tailor_business_id=business FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF stock.unit IN ('piece','pack','spool','set','cone','roll','box') AND mod(qty,1)<>0 THEN RAISE invalid_parameter_value; END IF;
 available:=stock.qty_on_hand-stock.reserved_qty;
 IF method IN ('reserve','release','consume_order') THEN
   IF g IS NULL THEN RAISE invalid_parameter_value; END IF;
   SELECT a.qty INTO alloc FROM public.studio_material_allocations a WHERE a.garment_id=g AND a.stock_id=p_id FOR UPDATE;
   alloc:=COALESCE(alloc,0);
   IF method='reserve' THEN
     IF qty>available THEN RAISE EXCEPTION 'Not enough unreserved stock.' USING ERRCODE='TP411'; END IF;
     reserve_delta:=qty;delta:=0;
   ELSE
     IF qty>alloc THEN RAISE EXCEPTION 'This garment has insufficient allocated material.' USING ERRCODE='TP411'; END IF;
     reserve_delta:=-qty;delta:=CASE WHEN method='consume_order' THEN -qty ELSE 0 END;
   END IF;
   IF alloc+reserve_delta=0 THEN DELETE FROM public.studio_material_allocations WHERE garment_id=g AND stock_id=p_id;
   ELSE INSERT INTO public.studio_material_allocations VALUES(g,p_id,alloc+reserve_delta)
    ON CONFLICT(garment_id,stock_id) DO UPDATE SET qty=EXCLUDED.qty; END IF;
 ELSIF method='purchase' THEN
   IF unit_minor IS NULL THEN RAISE invalid_parameter_value; END IF;
   delta:=qty;
 ELSIF method IN ('wastage','adjustment_out') THEN
   IF qty>available THEN RAISE EXCEPTION 'Not enough unreserved stock.' USING ERRCODE='TP411'; END IF;
   delta:=-qty;
 ELSIF method='adjustment_in' THEN delta:=qty;unit_minor:=COALESCE(unit_minor,stock.avg_cost_minor);
 ELSE RAISE invalid_parameter_value; END IF;
 cost:=round(qty*CASE WHEN delta>0 THEN unit_minor ELSE stock.avg_cost_minor END)::bigint;
 UPDATE public.tailor_inventory SET qty_on_hand=qty_on_hand+delta,reserved_qty=reserved_qty+reserve_delta,
  avg_cost_minor=CASE WHEN delta>0 THEN round((qty_on_hand*avg_cost_minor+delta*unit_minor)/(qty_on_hand+delta))::bigint ELSE avg_cost_minor END
 WHERE id=p_id;
 INSERT INTO public.tailor_inventory_movements(tailor_inventory_id,movement_type,delta_qty,tailoring_order_id,garment_id,cost_minor,notes,recorded_by)
 VALUES(p_id,CASE WHEN method IN ('adjustment_in','adjustment_out') THEN 'adjustment' ELSE method END,
  CASE WHEN delta=0 THEN reserve_delta ELSE delta END,order_ref,g,CASE WHEN delta<>0 THEN cost END,p->>'reason',p_actor) RETURNING id INTO entry;
 PERFORM public.identity_audit(p_actor,'studio.inventory.'||method,'tailor_inventory',p_id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',entry));
END $$;

CREATE FUNCTION public.studio_custody(p_actor uuid,p_org uuid,p_order uuid,p_key uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; m public.studio_customer_materials; material uuid:=(p->>'materialId')::uuid; g uuid:=(p->>'garmentId')::uuid;
 method text:=p->>'operation'; q numeric:=(p->>'quantity')::numeric; allocated numeric; difference numeric;
 cached jsonb; scope text;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.inventory');scope:='studio.custody:'||p_org;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('orderId',p_order));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 PERFORM 1 FROM public.tailoring_orders WHERE id=p_order AND tailor_business_id=business AND commercial_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF q IS NULL OR q<=0 OR scale(q)>3 THEN RAISE invalid_parameter_value; END IF;
 IF method='receive' THEN
   IF EXISTS(SELECT 1 FROM public.tailoring_orders WHERE id=p_order AND status IN ('cancelled','delivered')) THEN
    RAISE EXCEPTION 'This order is closed to new material receipts.' USING ERRCODE='TP409'; END IF;
   IF p->>'unit' IN ('piece','pack','spool','set','cone','roll','box') AND mod(q,1)<>0 THEN RAISE invalid_parameter_value; END IF;
   INSERT INTO public.studio_customer_materials(order_id,name,unit,condition,received) VALUES(p_order,p->>'name',p->>'unit',p->>'condition',q)
    RETURNING id INTO material;
 ELSE
   SELECT * INTO m FROM public.studio_customer_materials WHERE id=material AND order_id=p_order FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   IF m.unit IN ('piece','pack','spool','set','cone','roll','box') AND mod(q,1)<>0 THEN RAISE invalid_parameter_value; END IF;
   IF method='return' THEN
    IF q>m.received-m.reserved-m.used-m.returned THEN RAISE EXCEPTION 'Return only unused, unallocated customer material.' USING ERRCODE='TP409'; END IF;
    UPDATE public.studio_customer_materials SET returned=returned+q WHERE id=material;
   ELSIF method IN ('allocate','release','consume') THEN
    IF NOT EXISTS(SELECT 1 FROM public.tailoring_order_items WHERE id=g AND tailoring_order_id=p_order AND (method='release' OR item_status NOT IN ('cancelled','delivered'))) THEN RETURN NULL; END IF;
    SELECT qty INTO allocated FROM public.studio_custody_allocations WHERE material_id=material AND garment_id=g FOR UPDATE;
    allocated:=COALESCE(allocated,0);
    IF (method='allocate' AND q>m.received-m.reserved-m.used-m.returned) OR (method<>'allocate' AND q>allocated) THEN
     RAISE EXCEPTION 'Quantity exceeds the available customer material.' USING ERRCODE='TP409'; END IF;
    difference:=CASE WHEN method='allocate' THEN q ELSE -q END;
    IF allocated+difference=0 THEN DELETE FROM public.studio_custody_allocations WHERE garment_id=g AND material_id=material;
    ELSE INSERT INTO public.studio_custody_allocations VALUES(g,material,allocated+difference)
     ON CONFLICT(garment_id,material_id) DO UPDATE SET qty=EXCLUDED.qty; END IF;
    UPDATE public.studio_customer_materials SET reserved=reserved+difference,used=used+CASE WHEN method='consume' THEN q ELSE 0 END WHERE id=material;
   ELSE RAISE invalid_parameter_value; END IF;
 END IF;
 INSERT INTO public.studio_material_events(material_id,garment_id,actor_id,operation,qty,reason) VALUES(material,g,p_actor,method,q,p->>'reason');
 PERFORM public.identity_audit(p_actor,'studio.custody.'||method,'studio_customer_material',material,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',material));
END $$;

CREATE FUNCTION public.studio_procure(p_actor uuid,p_org uuid,p_item uuid,p_stock uuid,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; source public.order_items; stock public.tailor_inventory; received public.studio_procurement_receipts;
 qty numeric; unit text; cost bigint;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.inventory');
 IF business IS NULL THEN RETURN NULL; END IF;
 SELECT i.* INTO source FROM public.order_items i JOIN public.orders o ON o.id=i.order_id
 JOIN public.vendor_orders child ON child.id=i.vendor_order_id AND child.order_id=o.id
 WHERE i.id=p_item AND o.user_id=p_actor AND o.checkout_session_id IS NOT NULL AND child.status='delivered' AND i.cancelled_at IS NULL
 FOR UPDATE OF i;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF EXISTS(SELECT 1 FROM public.return_items ri JOIN public.return_requests r ON r.id=ri.return_request_id
  WHERE ri.order_item_id=p_item AND r.status<>'rejected') THEN RAISE EXCEPTION 'A return exists for this purchase line.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO received FROM public.studio_procurement_receipts WHERE order_item_id=p_item;
 IF FOUND THEN
   IF received.business_id<>business OR received.stock_id<>p_stock THEN RAISE EXCEPTION 'This item has already been received into inventory.' USING ERRCODE='TP409'; END IF;
   RETURN jsonb_build_object('id',p_item,'quantity',received.quantity::text);
 END IF;
 SELECT * INTO stock FROM public.tailor_inventory WHERE id=p_stock AND tailor_business_id=business FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 unit:=CASE source.commerce_snapshot->>'inventory_unit' WHEN 'meter' THEN 'meters' ELSE source.commerce_snapshot->>'inventory_unit' END;
 qty:=source.stock_quantity;
 IF qty IS NULL OR qty<=0 OR qty<>round(qty,3) OR unit IS DISTINCT FROM stock.unit OR
    (stock.unit IN ('piece','pack','spool','set','cone','roll','box') AND mod(qty,1)<>0) THEN RAISE EXCEPTION 'The item unit cannot enter this stock item.' USING ERRCODE='TP409'; END IF;
 cost:=source.line_total_minor;
 INSERT INTO public.studio_procurement_receipts VALUES(p_item,business,p_stock,qty,cost,p_actor,now());
 UPDATE public.tailor_inventory SET avg_cost_minor=round((qty_on_hand*avg_cost_minor+cost)/(qty_on_hand+qty))::bigint,
  qty_on_hand=qty_on_hand+qty WHERE id=p_stock;
 INSERT INTO public.tailor_inventory_movements(tailor_inventory_id,movement_type,delta_qty,cost_minor,notes,recorded_by)
 VALUES(p_stock,'purchase',qty,cost,'Delivered marketplace item',p_actor);
 PERFORM public.identity_audit(p_actor,'studio.procurement.received','order_item',p_item,p_request);
 RETURN jsonb_build_object('id',p_item,'quantity',qty::text);
END $$;

CREATE FUNCTION public.studio_record_receipt(p_actor uuid,p_org uuid,p_order uuid,p_key uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; o public.tailoring_orders; receipt public.studio_receipts; rid uuid; paid bigint; active_total bigint;
 amount bigint:=(p->>'amountMinor')::bigint; method text:=p->>'method'; account text; cached jsonb; scope text;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.finance');scope:='studio.receipt:'||p_org;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('orderId',p_order));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT * INTO o FROM public.tailoring_orders WHERE id=p_order AND tailor_business_id=business AND confirmed_at IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p->>'reversalId' IS NOT NULL THEN
  SELECT * INTO receipt FROM public.studio_receipts WHERE id=(p->>'reversalId')::uuid AND order_id=p_order FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF receipt.reversed_at IS NOT NULL THEN RAISE EXCEPTION 'This receipt has been reversed.' USING ERRCODE='TP409'; END IF;
  UPDATE public.studio_receipts SET reversed_by=p_actor,reversed_at=now(),reversal_reason=p->>'reason' WHERE id=receipt.id;
  account:=CASE WHEN receipt.method='cash' THEN 'studio_cash' ELSE 'studio_bank' END;
  PERFORM public.commerce_post_ledger('studio_reversal',receipt.id,receipt.amount_minor,'customer_receivable',account,p_actor,p_org);
  rid:=receipt.id;
 ELSE
  IF o.status='cancelled' THEN RAISE EXCEPTION 'This order is cancelled.' USING ERRCODE='TP409'; END IF;
  SELECT COALESCE(sum(amount_minor),0) INTO paid FROM public.studio_receipts WHERE order_id=o.id AND reversed_at IS NULL;
  SELECT COALESCE(sum((pricing_snapshot->>'totalMinor')::bigint),0) INTO active_total FROM public.tailoring_order_items
    WHERE tailoring_order_id=o.id AND item_status<>'cancelled';
  IF amount<=0 OR o.advance_paid_minor+paid+amount>active_total THEN RAISE EXCEPTION 'Amount exceeds the remaining balance.' USING ERRCODE='TP409'; END IF;
  INSERT INTO public.studio_receipts(order_id,amount_minor,method,external_reference,recorded_by)
  VALUES(o.id,amount,method,p->>'reference',p_actor) RETURNING id INTO rid;
  account:=CASE WHEN method='cash' THEN 'studio_cash' ELSE 'studio_bank' END;
  PERFORM public.commerce_post_ledger('studio_receipt',rid,amount,account,'customer_receivable',p_actor,p_org);
 END IF;
 PERFORM public.identity_audit(p_actor,'studio.receipt.recorded','studio_receipt',rid,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',rid,'verification','manual'));
END $$;

CREATE TRIGGER studio_stock_events_immutable BEFORE UPDATE OR DELETE ON public.tailor_inventory_movements
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();
CREATE TRIGGER studio_material_events_immutable BEFORE UPDATE OR DELETE ON public.studio_material_events
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

DO $$
DECLARE entity text;
BEGIN
 FOREACH entity IN ARRAY ARRAY['tailor_inventory','tailor_inventory_movements','studio_material_allocations','studio_customer_materials',
  'studio_custody_allocations','studio_material_events','studio_procurement_receipts','studio_receipts','business_expenses'] LOOP
  EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',entity);
  EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated',entity);
  IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN EXECUTE format('GRANT SELECT ON public.%I TO tailorpath_api',entity); END IF;
 END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.studio_stock_create(uuid,uuid,jsonb,text),public.studio_stock_move(uuid,uuid,uuid,uuid,jsonb,text),
 public.studio_custody(uuid,uuid,uuid,uuid,jsonb,text),public.studio_procure(uuid,uuid,uuid,uuid,text),
 public.studio_record_receipt(uuid,uuid,uuid,uuid,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.studio_stock_create(uuid,uuid,jsonb,text),public.studio_stock_move(uuid,uuid,uuid,uuid,jsonb,text),
   public.studio_custody(uuid,uuid,uuid,uuid,jsonb,text),public.studio_procure(uuid,uuid,uuid,uuid,text),
   public.studio_record_receipt(uuid,uuid,uuid,uuid,jsonb,text) TO tailorpath_api;
 END IF;
END $$;
