ALTER TABLE public.return_requests DROP CONSTRAINT return_requests_status_check;
ALTER TABLE public.return_requests ADD CONSTRAINT return_requests_status_check
 CHECK (status IN ('requested','under_review','approved','rejected','pickup_scheduled','received','inspected','refund_initiated',
 'replacement_shipped','resolved'));

CREATE TABLE public.commerce_replacement_shipments (
 return_id uuid PRIMARY KEY REFERENCES public.return_requests(id) ON DELETE RESTRICT,
 inventory_id uuid NOT NULL REFERENCES public.inventories(id),
 stock_quantity numeric NOT NULL CHECK(stock_quantity>0),
 carrier text NOT NULL,tracking_number text NOT NULL,dispatched_by uuid NOT NULL REFERENCES public.profiles(id),
 shipped_at timestamptz NOT NULL DEFAULT now(),delivered_at timestamptz,delivery_reference text,
 UNIQUE(carrier,tracking_number)
);
ALTER TABLE public.commerce_replacement_shipments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.commerce_replacement_shipments FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.commerce_replace_order_item(p_actor uuid,p_org uuid,p_id uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE rec public.return_requests; parent public.orders; item public.order_items; evidence public.commerce_replacement_shipments;
 seller uuid; qty numeric; units numeric; action text:=p->>'action';
BEGIN
 IF p_org IS NULL THEN
   IF NOT public.identity_has_permission(p_actor,'commerce.operations') THEN RAISE insufficient_privilege; END IF;
 ELSE
   IF action<>'dispatch' THEN RAISE insufficient_privilege; END IF;
   seller:=public.market_vendor(p_actor,p_org,'commerce.fulfill');
 END IF;
 SELECT r.* INTO rec FROM public.return_requests r JOIN public.vendor_orders v ON v.id=r.vendor_order_id
  WHERE r.id=p_id AND r.request_type='replacement' AND (seller IS NULL OR v.vendor_id=seller);
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO parent FROM public.orders WHERE id=rec.order_id FOR UPDATE;
 SELECT * INTO rec FROM public.return_requests WHERE id=p_id FOR UPDATE;
 SELECT * INTO evidence FROM public.commerce_replacement_shipments WHERE return_id=p_id FOR UPDATE;
 IF action='dispatch' THEN
   IF evidence.return_id IS NOT NULL THEN
     IF evidence.carrier IS DISTINCT FROM lower(p->>'carrier') OR evidence.tracking_number IS DISTINCT FROM p->>'tracking' THEN
       RAISE EXCEPTION 'Different replacement dispatch evidence is already recorded.' USING ERRCODE='TP409'; END IF;
     RETURN jsonb_build_object('id',p_id,'status',rec.status);
   END IF;
   IF rec.status<>'inspected' THEN RAISE EXCEPTION 'Replacement dispatch requires a completed inspection.' USING ERRCODE='TP409'; END IF;
   SELECT i.* INTO item FROM public.return_items r JOIN public.order_items i ON i.id=r.order_item_id WHERE r.return_request_id=p_id;
   SELECT quantity INTO qty FROM public.return_items WHERE return_request_id=p_id AND order_item_id=item.id;
   units:=round(qty*item.stock_quantity/item.quantity,6);
   IF units IS NULL OR units<=0 OR units*item.quantity<>qty*item.stock_quantity THEN
     RAISE EXCEPTION 'Replacement stock units are not representable for this quantity.' USING ERRCODE='TP409';
   END IF;
   UPDATE public.inventories SET available_qty=available_qty-units,version=version+1 WHERE id=item.inventory_id AND sellable_qty>=units;
   IF NOT FOUND THEN RAISE EXCEPTION 'Replacement stock is unavailable at the original inventory location.' USING ERRCODE='TP411'; END IF;
   PERFORM public.commerce_record_movement(item.inventory_id,'commit_sale',-units,parent.id,p_actor);
   INSERT INTO public.commerce_replacement_shipments(return_id,inventory_id,stock_quantity,carrier,tracking_number,dispatched_by)
   VALUES(p_id,item.inventory_id,units,lower(p->>'carrier'),p->>'tracking',p_actor);
   UPDATE public.return_requests SET status='replacement_shipped' WHERE id=p_id RETURNING * INTO rec;
 ELSIF action='delivered' THEN
   IF evidence.return_id IS NULL OR rec.status NOT IN ('replacement_shipped','resolved') THEN
     RAISE EXCEPTION 'Replacement delivery requires shipment evidence.' USING ERRCODE='TP409';
   END IF;
   IF evidence.delivered_at IS NOT NULL THEN RETURN jsonb_build_object('id',p_id,'status',rec.status); END IF;
   UPDATE public.commerce_replacement_shipments SET delivered_at=now(),delivery_reference=p->>'reference' WHERE return_id=p_id;
   UPDATE public.return_requests SET status='resolved' WHERE id=p_id RETURNING * INTO rec;
 ELSE RAISE invalid_parameter_value;
 END IF;
 PERFORM public.identity_audit(p_actor,'commerce.return.'||action,'return_request',p_id,p_request,jsonb_build_object('reason',p->>'reason'));
 PERFORM public.commerce_notify_order(parent.id,'commerce.replacement.'||action,'Replacement updated','Open your order to check the replacement status.');
 RETURN jsonb_build_object('id',p_id,'status',rec.status);
END $$;

CREATE OR REPLACE FUNCTION public.commerce_apply_webhook(p_id uuid) RETURNS text
 LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE e public.payment_webhook_events; result text; refund_id uuid; claim public.payments;
BEGIN
 SELECT * INTO e FROM public.payment_webhook_events WHERE id=p_id AND signature_verified AND provider='razorpay' FOR UPDATE;
 IF NOT FOUND OR e.processing_status IN ('processed','ignored') THEN RETURN 'already_processed'; END IF;
 IF e.event_type IN ('payment.captured','order.paid') AND e.payload->>'status'='captured' THEN
   result:=public.commerce_apply_capture(e.payload->>'orderId',e.payload->>'paymentId',(e.payload->>'amountMinor')::bigint,e.payload->>'currency');
 ELSIF e.event_type IN ('refund.processed','refund.failed') AND e.payload->>'status' IN ('processed','failed') THEN
   SELECT id INTO refund_id FROM public.refunds WHERE provider_refund_id=e.payload->>'refundId' AND commerce_key IS NOT NULL;
   SELECT * INTO claim FROM public.payments WHERE provider='razorpay' AND provider_payment_id=e.payload->>'paymentId';
   IF refund_id IS NULL THEN
     PERFORM public.commerce_exception('unlinked-refund:'||(e.payload->>'refundId'),claim.id,0,(e.payload->>'amountMinor')::bigint,
      'Provider refund is waiting for a known refund operation.');
     RETURN 'unlinked';
   END IF;
   IF e.payload->>'currency' IS NULL AND claim.id IS NULL THEN RETURN 'unlinked'; END IF;
   result:=public.commerce_record_refund(refund_id,e.payload->>'refundId',e.payload->>'paymentId',
     (e.payload->>'amountMinor')::bigint,COALESCE(e.payload->>'currency',claim.currency),e.payload->>'status');
 END IF;
 IF result='unlinked' THEN RETURN result; END IF;
 UPDATE public.payment_webhook_events SET processing_status=CASE WHEN result IS NULL THEN 'ignored' ELSE 'processed' END,
  processed_at=now(),error_message=NULL WHERE id=p_id;
 RETURN COALESCE(result,'ignored');
END $$;

REVOKE ALL ON FUNCTION public.commerce_replace_order_item(uuid,uuid,uuid,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT SELECT ON public.commerce_replacement_shipments TO tailorpath_api;
   GRANT EXECUTE ON FUNCTION public.commerce_replace_order_item(uuid,uuid,uuid,jsonb,text) TO tailorpath_api;
 END IF;
END $$;
