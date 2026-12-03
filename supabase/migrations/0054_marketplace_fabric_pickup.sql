ALTER TABLE public.tailor_businesses ADD COLUMN marketplace_fabric_pickup boolean NOT NULL DEFAULT false;

CREATE TABLE public.marketplace_fabric_pickups (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),order_id uuid NOT NULL UNIQUE REFERENCES public.tailoring_orders(id),
 requested_start timestamptz NOT NULL,address_snapshot jsonb,
 status text NOT NULL DEFAULT 'requested' CHECK(status IN ('requested','scheduled','handed_over','received','cancelled')),
 fabric jsonb NOT NULL,appointment_id uuid UNIQUE REFERENCES public.appointments(id),
 material_id uuid UNIQUE REFERENCES public.studio_customer_materials(id),created_at timestamptz NOT NULL DEFAULT now(),
 CHECK(status IN ('received','cancelled') OR address_snapshot IS NOT NULL),
 CHECK((status='received')=(material_id IS NOT NULL))
);
CREATE TABLE public.marketplace_fabric_handoffs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),pickup_id uuid NOT NULL REFERENCES public.marketplace_fabric_pickups(id),
 actor_id uuid NOT NULL REFERENCES public.profiles(id),stage text NOT NULL,occurred_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(pickup_id,stage)
);
CREATE TRIGGER fabric_handoff_immutable BEFORE UPDATE OR DELETE ON public.marketplace_fabric_handoffs
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();
ALTER TABLE public.marketplace_fabric_pickups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.marketplace_fabric_handoffs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.marketplace_fabric_pickups,public.marketplace_fabric_handoffs FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.marketplace_fabric_setting(p_actor uuid,p_org uuid,p_enabled boolean,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.settings');
 IF b IS NULL THEN RETURN NULL; END IF;
 UPDATE public.tailor_businesses SET marketplace_fabric_pickup=p_enabled WHERE id=b;
 PERFORM public.identity_audit(p_actor,'marketplace.fabric_pickup.settings','tailor_business',b,p_request);
 RETURN jsonb_build_object('id',b,'enabled',p_enabled);
END $$;

CREATE FUNCTION public.marketplace_fabric_command(p_actor uuid,p_org uuid,p_order uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE order_row public.tailoring_orders; req public.tailoring_requests; trip public.marketplace_fabric_pickups;
 target record; b uuid; verb text:=p->>'action'; next_stage text; reference jsonb; cached jsonb;
 scope text:='marketplace.fabric_pickup:'||COALESCE(p_org::text,'customer');
BEGIN
 IF verb NOT IN ('request','handover','cancel','schedule','receive') THEN RAISE invalid_parameter_value; END IF;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('orderId',p_order));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT r.* INTO req FROM public.tailoring_requests r WHERE converted_tailoring_order_id=p_order AND marketplace_version IS NOT NULL;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF verb IN ('schedule','receive') THEN
   b:=public.studio_business(p_actor,p_org,CASE WHEN verb='schedule' THEN 'studio.calendar' ELSE 'studio.inventory' END);
   IF b IS NULL OR b<>req.tailor_business_id THEN RETURN NULL; END IF;
 ELSE
   IF p_actor IS DISTINCT FROM req.customer_id THEN RETURN NULL; END IF;
 END IF;
 -- Calendar operations take this lock first to preserve the Studio calendar's concurrency rule.
 IF verb='schedule' THEN PERFORM 1 FROM public.tailor_businesses WHERE id=b FOR UPDATE; END IF;
 SELECT * INTO order_row FROM public.tailoring_orders WHERE id=p_order FOR UPDATE;
 IF order_row.status IN ('cancelled','delivered') AND verb NOT IN ('cancel','receive') THEN
   RAISE EXCEPTION 'This tailoring order is closed to new fabric pickup changes.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO trip FROM public.marketplace_fabric_pickups WHERE order_id=p_order FOR UPDATE;
 IF verb='request' AND trip.id IS NULL THEN
   IF NOT COALESCE((SELECT marketplace_fabric_pickup FROM public.tailor_businesses WHERE id=req.tailor_business_id),false)
     OR (p->>'requestedStart')::timestamptz<=clock_timestamp() THEN
     RAISE EXCEPTION 'Choose a future time with a studio that offers fabric pickup.' USING ERRCODE='TP409'; END IF;
   SELECT line1,line2,locality,city,state,pin_code AS pin,recipient_name AS recipient,phone_e164 AS phone INTO target
     FROM public.addresses WHERE id=(p->>'addressId')::uuid AND user_id=p_actor AND deleted_at IS NULL AND country_code='IN';
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose a current pickup address.' USING ERRCODE='TP404'; END IF;
   -- The store-managed service is restricted to the studio's home PIN until a coverage agreement is configured.
   IF target.pin IS DISTINCT FROM (SELECT pin_code FROM public.tailor_businesses WHERE id=req.tailor_business_id) THEN
     RAISE EXCEPTION 'Fabric pickup is unavailable for this PIN.' USING ERRCODE='TP413'; END IF;
   INSERT INTO public.marketplace_fabric_pickups(order_id,requested_start,address_snapshot,fabric)
     VALUES(p_order,(p->>'requestedStart')::timestamptz,to_jsonb(target),p-'action'-'requestedStart'-'addressId') RETURNING * INTO trip;
   next_stage:='requested';
 ELSIF verb='schedule' AND trip.status='requested' THEN
   IF (p->>'startsAt')::timestamptz<=clock_timestamp() THEN RAISE invalid_parameter_value; END IF;
   reference:=public.studio_save_operation(p_actor,p_org,'appointment',p_key,
     jsonb_build_object('customerId',order_row.tailor_customer_id,'orderId',p_order,'type','delivery',
       'startsAt',p->>'startsAt','minutes',p->'minutes','notes','Customer fabric pickup'),p_request);
   IF reference->>'id' IS NULL THEN RAISE EXCEPTION 'The Studio calendar did not reserve the pickup.' USING ERRCODE='TP409'; END IF;
   UPDATE public.marketplace_fabric_pickups SET status='scheduled',appointment_id=(reference->>'id')::uuid WHERE id=trip.id;
   next_stage:='scheduled';
 ELSIF verb='handover' AND trip.status='scheduled' THEN
   IF NOT EXISTS(SELECT 1 FROM public.appointments a WHERE a.id=trip.appointment_id AND a.status='scheduled' AND
      clock_timestamp()>=a.scheduled_at-interval '30 minutes' AND clock_timestamp()<=a.scheduled_at+interval '24 hours') THEN
     RAISE EXCEPTION 'Hand over the fabric during the scheduled pickup.' USING ERRCODE='TP409'; END IF;
   UPDATE public.marketplace_fabric_pickups SET status='handed_over' WHERE id=trip.id;
   next_stage:='handed_over';
 ELSIF verb='receive' AND trip.status='handed_over' THEN
   reference:=public.studio_custody(p_actor,p_org,p_order,p_key,
     trip.fabric||jsonb_build_object('operation','receive','condition',p->>'condition','quantity',COALESCE(p->>'quantity',trip.fabric->>'quantity'),'reason','Verified customer fabric pickup'),p_request);
   IF reference->>'id' IS NULL THEN RAISE EXCEPTION 'The Studio did not record the fabric receipt.' USING ERRCODE='TP409'; END IF;
   UPDATE public.marketplace_fabric_pickups SET status='received',material_id=(reference->>'id')::uuid,address_snapshot=NULL WHERE id=trip.id;
   next_stage:='received';
 ELSIF verb='cancel' AND trip.status='requested' THEN
   UPDATE public.marketplace_fabric_pickups SET status='cancelled',address_snapshot=NULL WHERE id=trip.id;
   next_stage:='cancelled';
 ELSE
   RAISE EXCEPTION 'This fabric pickup action is unavailable.' USING ERRCODE='TP409';
 END IF;
 INSERT INTO public.marketplace_fabric_handoffs(pickup_id,actor_id,stage) VALUES(trip.id,p_actor,next_stage);
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
 SELECT CASE WHEN verb IN ('schedule','receive') THEN req.customer_id ELSE o.owner_user_id END,
   'order','Fabric pickup updated','Open the linked booking to see the new status.',
   CASE WHEN verb IN ('schedule','receive') THEN '/tailoring/bookings/'||p_order ELSE '/studio/marketplace' END,
   jsonb_build_object('pickupId',trip.id)
 FROM public.tailor_businesses t JOIN public.organizations o ON o.id=t.organization_id WHERE t.id=req.tailor_business_id;
 PERFORM public.identity_audit(p_actor,'marketplace.fabric_pickup.'||next_stage,'fabric_pickup',trip.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',trip.id,'status',next_stage));
END $$;

REVOKE ALL ON FUNCTION public.marketplace_fabric_command(uuid,uuid,uuid,uuid,jsonb,text),
 public.marketplace_fabric_setting(uuid,uuid,boolean,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  CREATE POLICY marketplace_fabric_api ON public.marketplace_fabric_pickups FOR SELECT TO tailorpath_api USING (true);
  CREATE POLICY marketplace_fabric_events_api ON public.marketplace_fabric_handoffs FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.marketplace_fabric_pickups,public.marketplace_fabric_handoffs TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.marketplace_fabric_command(uuid,uuid,uuid,uuid,jsonb,text),
   public.marketplace_fabric_setting(uuid,uuid,boolean,text) TO tailorpath_api;
 END IF;
END
$migration$;

CREATE FUNCTION public.marketplace_customer_material_required() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.item_status='cutting' AND OLD.item_status IS DISTINCT FROM 'cutting' AND NEW.fabric_details='customer'
   AND EXISTS(SELECT 1 FROM public.tailoring_requests r WHERE r.converted_tailoring_order_id=NEW.tailoring_order_id
     AND r.marketplace_version IS NOT NULL)
   AND NOT EXISTS(SELECT 1 FROM public.studio_custody_allocations a JOIN public.studio_customer_materials m ON m.id=a.material_id
     WHERE a.garment_id=NEW.id AND m.order_id=NEW.tailoring_order_id)
 THEN RAISE EXCEPTION 'Receive and allocate the customer’s fabric before cutting.' USING ERRCODE='TP409'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER marketplace_confirm_fabric_before_cutting BEFORE UPDATE OF item_status ON public.tailoring_order_items
 FOR EACH ROW EXECUTE FUNCTION public.marketplace_customer_material_required();
REVOKE ALL ON FUNCTION public.marketplace_customer_material_required() FROM PUBLIC,anon,authenticated;
