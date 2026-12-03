ALTER TABLE public.tailoring_orders ADD COLUMN studio_version int NOT NULL DEFAULT 1,ADD COLUMN commercial_snapshot jsonb,
 ADD COLUMN confirmed_at timestamptz;
ALTER TABLE public.tailoring_orders DROP CONSTRAINT tailoring_orders_status_check;
ALTER TABLE public.tailoring_orders ADD CHECK(status IN ('draft','confirmed','cutting','stitching','trial','alteration','ready','delivered','cancelled','on_hold',
 'in_production','partially_ready','partially_delivered'));
ALTER TABLE public.tailoring_order_items ADD COLUMN version int NOT NULL DEFAULT 1,
 ADD COLUMN measurement_version_id uuid REFERENCES public.measurement_versions(id) ON DELETE RESTRICT,
 ADD COLUMN measurement_snapshot jsonb,ADD COLUMN studio_spec jsonb,ADD COLUMN pricing_snapshot jsonb,ADD COLUMN previous_stage text;
ALTER TABLE public.staff_assignments ADD COLUMN garment_id uuid REFERENCES public.tailoring_order_items(id) ON DELETE RESTRICT;
ALTER TABLE public.staff_assignments DROP CONSTRAINT staff_assignments_status_check;
ALTER TABLE public.staff_assignments ADD CHECK(status IN ('assigned','in_progress','completed','reassigned','cancelled'));
CREATE UNIQUE INDEX studio_assignment_current ON public.staff_assignments(garment_id,stage) WHERE status IN ('assigned','in_progress') AND garment_id IS NOT NULL;
CREATE INDEX studio_orders_cursor ON public.tailoring_orders(tailor_business_id,id) WHERE commercial_snapshot IS NOT NULL;
CREATE INDEX studio_order_items_lookup ON public.tailoring_order_items(tailoring_order_id,id);
CREATE INDEX studio_staff_assigned_work ON public.staff_assignments(staff_id,garment_id,status);

CREATE TABLE public.studio_garment_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),garment_id uuid NOT NULL REFERENCES public.tailoring_order_items(id),
 old_stage text NOT NULL,new_stage text NOT NULL, actor_id uuid REFERENCES public.profiles(id),reason text,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX studio_garment_history ON public.studio_garment_events(garment_id,created_at DESC,id);
CREATE TRIGGER studio_garment_history_immutable BEFORE UPDATE OR DELETE ON public.studio_garment_events
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE TABLE public.studio_designs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),business_id uuid NOT NULL REFERENCES public.tailor_businesses(id),
 name text NOT NULL,garment_type_id uuid REFERENCES public.garment_types(id),description text NOT NULL,archived_at timestamptz,
 reference_path text,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX studio_designs_business ON public.studio_designs(business_id,id) WHERE archived_at IS NULL;
CREATE TABLE public.studio_price_list (
 business_id uuid NOT NULL REFERENCES public.tailor_businesses(id),garment_type_id uuid NOT NULL REFERENCES public.garment_types(id),
 unit_price_minor bigint NOT NULL CHECK(unit_price_minor>=0),PRIMARY KEY(business_id,garment_type_id)
);

CREATE FUNCTION public.studio_create_order(p_actor uuid,p_org uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; customer uuid:=(p->>'customerId')::uuid; order_id uuid; garment public.garment_types; entry jsonb;
 revision uuid; measurement_id uuid; measured jsonb; design jsonb; unit_cost bigint; qty int; subtotal bigint:=0;
 additions bigint; deduction bigint; gross bigint; tax bigint; rate int; pricing jsonb; cached jsonb; scope text; parent uuid:=(p->>'parentId')::uuid;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.orders');
 scope:='studio.order:'||p_org;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p);
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 PERFORM 1 FROM public.tailor_customers WHERE id=customer AND tailor_business_id=business AND deleted_at IS NULL FOR SHARE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF parent IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.tailoring_orders WHERE id=parent AND tailor_business_id=business AND tailor_customer_id=customer)
 THEN RETURN NULL; END IF;
 IF jsonb_array_length(p->'garments') NOT BETWEEN 1 AND 40 THEN RAISE invalid_parameter_value; END IF;
 SELECT COALESCE((studio_settings->>'taxBps')::int,0) INTO rate FROM public.tailor_businesses WHERE id=business FOR SHARE;
 INSERT INTO public.tailoring_orders(tailor_business_id,tailor_customer_id,parent_order_id,status,priority,delivery_due_at,notes,created_by)
 VALUES(business,customer,parent,'draft',p->>'priority',(p->>'dueAt')::timestamptz,p->>'notes',p_actor) RETURNING id INTO order_id;
 FOR entry IN SELECT value FROM jsonb_array_elements(p->'garments') LOOP
   SELECT * INTO garment FROM public.garment_types WHERE id=(entry->>'garmentTypeId')::uuid AND is_active;
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose an active garment type.' USING ERRCODE='22023'; END IF;
   revision:=(entry->>'measurementVersionId')::uuid;measured:=NULL;measurement_id:=NULL;design:=NULL;
   IF revision IS NOT NULL THEN
    SELECT m.id,jsonb_build_object('measurementId',m.id,'revisionId',v.id,'version',v.version_number,'unit',v.unit,
     'values',v.values,'template',v.template_snapshot,'measuredOn',v.measured_on)
    INTO measurement_id,measured FROM public.measurement_versions v JOIN public.customer_measurements m ON m.id=v.measurement_id
    WHERE v.id=revision AND m.tailor_business_id=business AND m.tailor_customer_id=customer AND m.garment_type_id=garment.id AND v.template_snapshot IS NOT NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'Select an applicable measurement revision for this customer.' USING ERRCODE='TP409'; END IF;
   END IF;
   IF entry->>'designId' IS NOT NULL THEN
    SELECT jsonb_build_object('id',d.id,'name',d.name,'description',d.description,'hasReference',d.reference_path IS NOT NULL) INTO design FROM public.studio_designs d
    WHERE id=(entry->>'designId')::uuid AND business_id=business AND archived_at IS NULL AND (d.garment_type_id IS NULL OR d.garment_type_id=garment.id);
    IF NOT FOUND THEN RETURN NULL; END IF;
   END IF;
   qty:=(entry->>'quantity')::int;
   SELECT COALESCE((SELECT l.unit_price_minor FROM public.studio_price_list l WHERE business_id=business AND garment_type_id=garment.id),garment.default_base_price_minor) INTO unit_cost;
   additions:=COALESCE((entry->>'additionsMinor')::bigint,0);
   deduction:=COALESCE((entry->>'discountMinor')::bigint,0);
   IF deduction>unit_cost*qty+additions THEN RAISE EXCEPTION 'A garment discount exceeds its price.' USING ERRCODE='22023'; END IF;
   gross:=unit_cost*qty+additions-deduction;
   tax:=round(gross::numeric*rate/(10000+rate))::bigint;
   pricing:=jsonb_build_object('baseMinor',unit_cost::text,'additionsMinor',additions::text,'discountMinor',deduction::text,
    'totalMinor',gross::text,'taxMinor',tax::text,'taxBps',rate);
   INSERT INTO public.tailoring_order_items(tailoring_order_id,garment_type_id,measurement_id,measurement_version_id,measurement_snapshot,title,
     quantity,unit_price_minor,fabric_details,stitching_instructions,item_status,studio_spec,pricing_snapshot)
   VALUES(order_id,garment.id,measurement_id,revision,measured,COALESCE(entry->>'title',garment.name),qty,unit_cost,
     entry->>'fabric',entry->>'instructions','draft',jsonb_build_object('fit',entry->>'fit','design',design,'widthMm',entry->>'widthMm',
      'workflow',COALESCE(entry->>'workflow','standard'),'customization',COALESCE(entry->'customization','{}')),pricing);
   subtotal:=subtotal+gross;
 END LOOP;
 UPDATE public.tailoring_orders SET total_amount_minor=subtotal,
  commercial_snapshot=jsonb_build_object('totalMinor',subtotal::text,'taxBps',rate,'currency','INR','pricingBasis','inclusive')
 WHERE id=order_id;
 INSERT INTO public.tailoring_order_status_history(tailoring_order_id,to_status,actor_id) VALUES(order_id,'draft',p_actor);
 PERFORM public.identity_audit(p_actor,'studio.order.created','tailoring_order',order_id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',order_id,'version',1,'totalMinor',subtotal::text));
END $$;

CREATE FUNCTION public.studio_order_state(p_order uuid,p_next text,p_actor uuid,p_reason text)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE before_state text;
BEGIN
 SELECT status INTO before_state FROM public.tailoring_orders WHERE id=p_order FOR UPDATE;
 IF before_state=p_next THEN RETURN; END IF;
 UPDATE public.tailoring_orders SET status=p_next,studio_version=studio_version+1,
  confirmed_at=CASE WHEN p_next='confirmed' THEN COALESCE(confirmed_at,now()) ELSE confirmed_at END,
  delivered_at=CASE WHEN p_next='delivered' THEN now() ELSE delivered_at END WHERE id=p_order;
 INSERT INTO public.tailoring_order_status_history(tailoring_order_id,from_status,to_status,actor_id,notes)
 VALUES(p_order,before_state,p_next,p_actor,p_reason);
 INSERT INTO public.outbox_events(aggregate_type,aggregate_id,event_type,payload)
 VALUES('tailoring_order',p_order,'studio.order.'||p_next,'{}');
END $$;

CREATE FUNCTION public.studio_confirm_order(p_actor uuid,p_org uuid,p_id uuid,p_version int,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; item public.tailoring_orders;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.orders');
 SELECT * INTO item FROM public.tailoring_orders WHERE id=p_id AND tailor_business_id=business AND commercial_snapshot IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF item.status<>'draft' OR item.studio_version<>p_version THEN RAISE EXCEPTION 'Refresh the order before confirming.' USING ERRCODE='TP409'; END IF;
 UPDATE public.tailoring_order_items SET item_status=CASE WHEN measurement_snapshot IS NULL AND studio_spec->>'workflow'<>'alteration'
   THEN 'measurement_pending' ELSE 'confirmed' END,version=version+1 WHERE tailoring_order_id=p_id;
 PERFORM public.studio_order_state(p_id,'confirmed',p_actor,NULL);
 PERFORM public.identity_audit(p_actor,'studio.order.confirmed','tailoring_order',p_id,p_request);
 RETURN jsonb_build_object('id',p_id,'version',item.studio_version+1);
END $$;

CREATE FUNCTION public.studio_assigned(p_actor uuid,p_garment uuid,p_stage text DEFAULT NULL)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.staff_assignments a JOIN public.tailor_staff s ON s.id=a.staff_id AND s.is_active
  WHERE s.user_id=p_actor AND a.garment_id=p_garment AND a.status IN ('assigned','in_progress')
  AND (p_stage IS NULL OR a.stage=p_stage OR (p_stage IN ('trial_ready','trial_completed','quality_check','ready','delivered') AND a.stage='finishing')))
$$;

CREATE FUNCTION public.studio_garment_update(p_actor uuid,p_org uuid,p_order uuid,p_garment uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; o public.tailoring_orders; g public.tailoring_order_items; next text:=p->>'stage'; from_stage text; workflow text;
 snapshot jsonb; measurement uuid; permitted boolean; derived text;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.production');
 SELECT * INTO o FROM public.tailoring_orders WHERE id=p_order AND tailor_business_id=business AND confirmed_at IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO g FROM public.tailoring_order_items WHERE id=p_garment AND tailoring_order_id=o.id FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF NOT (public.identity_org_permission(p_actor,p_org,'studio.assignments') OR public.studio_assigned(p_actor,p_garment)) THEN RETURN NULL; END IF;
 IF g.version IS DISTINCT FROM (p->>'version')::int THEN RAISE EXCEPTION 'Garment version changed. Refresh before updating.' USING ERRCODE='TP409'; END IF;
 IF g.item_status IN ('cancelled','delivered') THEN RAISE EXCEPTION 'The garment is already closed.' USING ERRCODE='TP409'; END IF;
 IF NOT public.identity_org_permission(p_actor,p_org,'studio.assignments') AND NOT (public.studio_assigned(p_actor,g.id,next) OR public.studio_assigned(p_actor,g.id,g.item_status)) THEN RAISE insufficient_privilege; END IF;
 workflow:=g.studio_spec->>'workflow'; from_stage:=g.item_status;
 permitted:=CASE from_stage
  WHEN 'measurement_pending' THEN next='confirmed' AND p->>'measurementVersionId' IS NOT NULL
  WHEN 'confirmed' THEN next=CASE WHEN workflow='alteration' THEN 'alteration' ELSE 'cutting' END
  WHEN 'cutting' THEN next='stitching'
  WHEN 'stitching' THEN next IN ('embroidery','trial_ready') OR (workflow='no_trial' AND next='quality_check')
  WHEN 'embroidery' THEN next='trial_ready' OR (workflow='no_trial' AND next='quality_check')
  WHEN 'trial_ready' THEN next='trial_completed'
  WHEN 'trial_completed' THEN next IN ('alteration','quality_check')
  WHEN 'alteration' THEN next='quality_check'
  WHEN 'quality_check' THEN next IN ('ready','alteration')
  WHEN 'ready' THEN next='delivered'
  WHEN 'on_hold' THEN next=g.previous_stage
  ELSE false END;
 IF next='cancelled' OR (next='on_hold' AND from_stage<>'on_hold') THEN
   permitted:=p->>'reason' IS NOT NULL AND public.identity_org_permission(p_actor,p_org,'studio.assignments');
 END IF;
 IF next='cancelled' AND EXISTS(SELECT 1 FROM public.studio_documents WHERE order_id=o.id AND kind='final_bill') THEN
   RAISE EXCEPTION 'Reconcile the issued final bill before cancelling any garment.' USING ERRCODE='TP409'; END IF;
 IF next='cancelled' AND EXISTS(SELECT 1 FROM public.studio_receipts WHERE order_id=o.id AND reversed_at IS NULL) THEN
   RAISE EXCEPTION 'Reverse or reconcile recorded payments before cancelling a garment.' USING ERRCODE='TP409'; END IF;
 IF next IN ('cancelled','delivered') AND (EXISTS(SELECT 1 FROM public.studio_material_allocations WHERE garment_id=g.id)
  OR EXISTS(SELECT 1 FROM public.studio_custody_allocations WHERE garment_id=g.id)) THEN
  RAISE EXCEPTION 'Reconcile this garment’s material allocations before closing it.' USING ERRCODE='TP409'; END IF;
 IF NOT COALESCE(permitted,false) THEN RAISE EXCEPTION 'This garment cannot move to that stage.' USING ERRCODE='TP409'; END IF;
 IF from_stage='measurement_pending' AND next='confirmed' THEN
   SELECT m.id,jsonb_build_object('measurementId',m.id,'revisionId',v.id,'version',v.version_number,'unit',v.unit,
    'values',v.values,'template',v.template_snapshot,'measuredOn',v.measured_on)
   INTO measurement,snapshot FROM public.measurement_versions v JOIN public.customer_measurements m ON m.id=v.measurement_id
   WHERE v.id=(p->>'measurementVersionId')::uuid AND m.tailor_business_id=business AND m.tailor_customer_id=o.tailor_customer_id
    AND m.garment_type_id=g.garment_type_id AND v.template_snapshot IS NOT NULL;
   IF NOT FOUND THEN RAISE EXCEPTION 'Select the correct garment measurement revision.' USING ERRCODE='TP409'; END IF;
 END IF;
 UPDATE public.tailoring_order_items SET item_status=next,version=version+1,
  previous_stage=CASE WHEN next='on_hold' THEN from_stage END,measurement_id=COALESCE(measurement,measurement_id),
  measurement_version_id=CASE WHEN snapshot IS NOT NULL THEN (p->>'measurementVersionId')::uuid ELSE measurement_version_id END,
  measurement_snapshot=COALESCE(snapshot,measurement_snapshot) WHERE id=g.id;
 UPDATE public.staff_assignments SET status=CASE WHEN next='cancelled' THEN 'cancelled' ELSE 'completed' END
  WHERE garment_id=g.id AND status IN ('assigned','in_progress') AND (next='cancelled' OR (stage=from_stage AND next<>'on_hold'));
 UPDATE public.staff_assignments SET status='in_progress' WHERE garment_id=g.id AND stage=next AND status='assigned';
 INSERT INTO public.studio_garment_events(garment_id,old_stage,new_stage,actor_id,reason) VALUES(g.id,from_stage,next,p_actor,p->>'reason');
 SELECT CASE WHEN bool_and(item_status='cancelled') THEN 'cancelled'
   WHEN bool_and(item_status IN ('delivered','cancelled')) THEN 'delivered'
   WHEN bool_or(item_status='delivered') THEN 'partially_delivered'
   WHEN bool_and(item_status IN ('ready','cancelled')) THEN 'ready'
   WHEN bool_or(item_status='ready') THEN 'partially_ready'
   WHEN bool_and(item_status='on_hold') THEN 'on_hold'
   WHEN bool_and(item_status IN ('confirmed','measurement_pending','cancelled')) THEN 'confirmed' ELSE 'in_production' END
 INTO derived FROM public.tailoring_order_items WHERE tailoring_order_id=o.id;
 PERFORM public.studio_order_state(o.id,derived,p_actor,p->>'reason');
 PERFORM public.identity_audit(p_actor,'studio.garment.'||next,'tailoring_order_item',g.id,p_request);
 RETURN jsonb_build_object('id',g.id,'version',g.version+1,'stage',next,'orderStatus',derived);
END $$;

CREATE FUNCTION public.studio_assign(p_actor uuid,p_org uuid,p_order uuid,p_garment uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; staff uuid:=(p->>'staffId')::uuid; assigned uuid; step text:=p->>'stage';
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.assignments');
 PERFORM 1 FROM public.tailoring_orders o WHERE id=p_order AND tailor_business_id=business AND o.status NOT IN ('draft','delivered','cancelled') FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM 1 FROM public.tailoring_order_items WHERE id=p_garment AND tailoring_order_id=p_order AND item_status NOT IN ('delivered','cancelled') FOR UPDATE;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.tailor_staff WHERE id=staff AND tailor_business_id=business AND is_active) THEN RETURN NULL; END IF;
 UPDATE public.staff_assignments SET status='reassigned' WHERE garment_id=p_garment AND stage=step AND status IN ('assigned','in_progress');
 INSERT INTO public.staff_assignments(tailoring_order_id,staff_id,garment_id,stage,due_at)
 VALUES(p_order,staff,p_garment,step,(p->>'dueAt')::timestamptz) RETURNING id INTO assigned;
 PERFORM public.identity_audit(p_actor,'studio.garment.assigned','staff_assignment',assigned,p_request);
 RETURN jsonb_build_object('id',assigned);
END $$;

CREATE FUNCTION public.studio_order_view(p_actor uuid,p_org uuid,p_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; o public.tailoring_orders; broader boolean; finance boolean; production boolean;
BEGIN
 business:=public.studio_business(p_actor,p_org,NULL);
 SELECT * INTO o FROM public.tailoring_orders WHERE id=p_id AND tailor_business_id=business AND commercial_snapshot IS NOT NULL;
 IF NOT FOUND THEN RETURN NULL; END IF;
 broader:=public.identity_org_permission(p_actor,p_org,'studio.orders') OR public.identity_org_permission(p_actor,p_org,'studio.assignments');
 finance:=public.identity_org_permission(p_actor,p_org,'studio.finance');
 production:=public.identity_org_permission(p_actor,p_org,'studio.production');
 IF NOT (broader OR finance OR (production AND EXISTS(SELECT 1 FROM public.tailoring_order_items g WHERE g.tailoring_order_id=o.id AND public.studio_assigned(p_actor,g.id)))) THEN RETURN NULL; END IF;
 RETURN jsonb_build_object('id',o.id,'number',o.order_number,'status',o.status,'priority',o.priority,'version',o.studio_version,'dueAt',o.delivery_due_at,
  'customerId',CASE WHEN broader THEN o.tailor_customer_id END,
  'customer',CASE WHEN broader THEN (SELECT full_name FROM public.tailor_customers WHERE id=o.tailor_customer_id) END,
  'canManage',broader,'canFinance',finance,'canAssign',public.identity_org_permission(p_actor,p_org,'studio.assignments'),'canProduce',production,
  'totalMinor',CASE WHEN broader OR finance THEN o.total_amount_minor::text END,
  'billableMinor',CASE WHEN broader OR finance THEN (SELECT COALESCE(sum((g.pricing_snapshot->>'totalMinor')::bigint),0)::text FROM public.tailoring_order_items g
    WHERE g.tailoring_order_id=o.id AND g.item_status<>'cancelled') END,
  'garments',COALESCE((SELECT jsonb_agg(jsonb_build_object('id',g.id,'title',g.title,'quantity',g.quantity,'stage',g.item_status,'version',g.version,
    'garmentTypeId',g.garment_type_id,'measurement',CASE WHEN broader OR production THEN g.measurement_snapshot END,
    'spec',CASE WHEN broader OR production THEN g.studio_spec END,'previousStage',g.previous_stage,
    'pricing',CASE WHEN broader OR finance THEN g.pricing_snapshot END,'instructions',CASE WHEN broader OR production THEN g.stitching_instructions END,
    'assignments',CASE WHEN broader OR production THEN COALESCE((SELECT jsonb_agg(jsonb_build_object('id',a.id,'staff',s.staff_name,'stage',a.stage,'status',a.status))
      FROM public.staff_assignments a JOIN public.tailor_staff s ON s.id=a.staff_id WHERE a.garment_id=g.id AND a.status IN ('assigned','in_progress')),'[]') ELSE '[]'::jsonb END)
   ORDER BY g.created_at,g.id) FROM public.tailoring_order_items g WHERE g.tailoring_order_id=o.id AND (broader OR finance OR public.studio_assigned(p_actor,g.id))),'[]'),
  'history',CASE WHEN broader THEN COALESCE((SELECT jsonb_agg(to_jsonb(h)) FROM (
    SELECT to_status,created_at FROM public.tailoring_order_status_history WHERE tailoring_order_id=o.id ORDER BY created_at DESC,id DESC LIMIT 50) h),'[]') ELSE '[]'::jsonb END);
END $$;

ALTER TABLE public.studio_garment_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.studio_designs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.studio_price_list ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.studio_garment_events,public.studio_designs,public.studio_price_list,public.tailoring_orders,public.tailoring_order_items,
 public.tailoring_order_status_history,public.staff_assignments,public.tailor_staff,public.tailoring_order_attachments FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.studio_create_order(uuid,uuid,uuid,jsonb,text),public.studio_order_state(uuid,text,uuid,text),
 public.studio_confirm_order(uuid,uuid,uuid,int,text),public.studio_assigned(uuid,uuid,text),public.studio_garment_update(uuid,uuid,uuid,uuid,jsonb,text),
 public.studio_assign(uuid,uuid,uuid,uuid,jsonb,text),public.studio_order_view(uuid,uuid,uuid) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.studio_garment_events,public.studio_designs,public.studio_price_list,public.tailoring_orders,public.tailoring_order_items,
   public.tailoring_order_status_history,public.staff_assignments,public.tailor_staff TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.studio_create_order(uuid,uuid,uuid,jsonb,text),public.studio_confirm_order(uuid,uuid,uuid,int,text),
   public.studio_assigned(uuid,uuid,text),public.studio_garment_update(uuid,uuid,uuid,uuid,jsonb,text),
   public.studio_assign(uuid,uuid,uuid,uuid,jsonb,text),public.studio_order_view(uuid,uuid,uuid) TO tailorpath_api;
 END IF;
END $$;
