-- Consent is scoped to one order and garment. Grant payloads never enter quote or discovery projections.
CREATE TABLE public.marketplace_measurement_grants (
 garment_id uuid PRIMARY KEY REFERENCES public.tailoring_order_items(id) ON DELETE RESTRICT,
 order_id uuid NOT NULL REFERENCES public.tailoring_orders(id) ON DELETE RESTRICT,
 template_id uuid NOT NULL REFERENCES public.measurement_templates(id),
 unit text NOT NULL CHECK(unit IN ('in','cm','mm')),values jsonb NOT NULL,
 revision int NOT NULL CHECK(revision>0),shared_at timestamptz NOT NULL DEFAULT now(),revoked_at timestamptz
);
ALTER TABLE public.marketplace_measurement_grants ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.marketplace_measurement_grants FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.market_measurement_share(p_user uuid,p_order uuid,p_garment uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE garment public.tailoring_order_items; grant_row public.marketplace_measurement_grants; template public.measurement_templates;
 field record; definition jsonb; measure numeric; measure_unit text:=p->>'unit'; current_revision int;
BEGIN
 SELECT g.* INTO garment FROM public.tailoring_requests r JOIN public.tailoring_order_items g ON g.tailoring_order_id=r.converted_tailoring_order_id
   WHERE r.customer_id=p_user AND r.marketplace_version IS NOT NULL AND r.converted_tailoring_order_id=p_order AND g.id=p_garment FOR UPDATE OF g;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO grant_row FROM public.marketplace_measurement_grants WHERE garment_id=p_garment FOR UPDATE;
 current_revision:=COALESCE(grant_row.revision,0);
 IF current_revision IS DISTINCT FROM (p->>'revision')::int THEN
   RAISE EXCEPTION 'Refresh the measurement grant before changing it.' USING ERRCODE='TP409'; END IF;
 IF p->>'action'='revoke' THEN
   IF current_revision=0 THEN RETURN NULL; END IF;
   UPDATE public.marketplace_measurement_grants SET revoked_at=now(),revision=revision+1,values='{}' WHERE garment_id=p_garment;
 ELSE
   IF p->>'action' IS DISTINCT FROM 'share' OR garment.item_status NOT IN ('measurement_pending','confirmed') THEN
     RAISE EXCEPTION 'Measurements can be shared before production starts.' USING ERRCODE='TP409'; END IF;
   SELECT m.* INTO template FROM public.measurement_templates m WHERE m.id=(p->>'templateId')::uuid
    AND m.garment_type_id=garment.garment_type_id AND m.is_system AND m.tailor_business_id IS NULL;
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose a system template for this garment.' USING ERRCODE='22023'; END IF;
   IF jsonb_typeof(p->'values') IS DISTINCT FROM 'object' OR p->'values'='{}' THEN RAISE invalid_parameter_value; END IF;
   FOR field IN SELECT key,value FROM jsonb_each_text(p->'values') LOOP
     SELECT value INTO definition FROM jsonb_array_elements(template.fields) WHERE value->>'key'=field.key;
     measure:=public.studio_measurement_microns(field.value,measure_unit);
     IF definition IS NULL OR measure IS NULL OR measure<=0
      OR measure<public.studio_measurement_microns(definition->>'min',template.unit)
      OR measure>public.studio_measurement_microns(definition->>'max',template.unit)
     THEN RAISE EXCEPTION 'A shared field does not match this garment template.' USING ERRCODE='22023'; END IF;
   END LOOP;
   INSERT INTO public.marketplace_measurement_grants(garment_id,order_id,template_id,unit,values,revision)
    VALUES(p_garment,p_order,template.id,measure_unit,p->'values',1)
    ON CONFLICT(garment_id) DO UPDATE SET template_id=EXCLUDED.template_id,unit=EXCLUDED.unit,
      values=EXCLUDED.values,revision=marketplace_measurement_grants.revision+1,revoked_at=NULL,shared_at=now();
 END IF;
 PERFORM public.identity_audit(p_user,'marketplace.measurements.'||(p->>'action'),'tailoring_order_item',p_garment,p_request);
 RETURN jsonb_build_object('id',p_garment,'revision',current_revision+1,'shared',p->>'action'='share');
END $$;

CREATE FUNCTION public.market_measurement_view(p_user uuid,p_org uuid,p_order uuid,p_garment uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE linked record; grant_row public.marketplace_measurement_grants; own boolean; options jsonb;
BEGIN
 SELECT r.customer_id,o.tailor_business_id,g.garment_type_id INTO linked FROM public.tailoring_requests r
 JOIN public.tailoring_orders o ON o.id=r.converted_tailoring_order_id
 JOIN public.tailoring_order_items g ON g.tailoring_order_id=o.id AND g.id=p_garment
 WHERE o.id=p_order AND r.marketplace_version IS NOT NULL;
 IF NOT FOUND THEN RETURN NULL; END IF;
 own:=linked.customer_id=p_user;
 IF NOT own AND (p_org IS NULL OR public.studio_business(p_user,p_org,'studio.measurements') IS DISTINCT FROM linked.tailor_business_id)
 THEN RETURN NULL; END IF;
 SELECT * INTO grant_row FROM public.marketplace_measurement_grants WHERE garment_id=p_garment AND order_id=p_order;
 IF NOT own AND (grant_row.garment_id IS NULL OR grant_row.revoked_at IS NOT NULL) THEN RETURN NULL; END IF;
 IF own THEN
   SELECT COALESCE(jsonb_agg(jsonb_build_object('id',t.id,'name',t.name,'fields',t.fields,'unit',t.unit)),'[]')
    INTO options FROM (SELECT id,name,fields,unit FROM public.measurement_templates
      WHERE garment_type_id=linked.garment_type_id AND is_system AND tailor_business_id IS NULL
      ORDER BY template_version DESC,id LIMIT 12) t;
 END IF;
 RETURN jsonb_build_object('id',p_garment,'templates',options,'templateId',grant_row.template_id,'unit',grant_row.unit,
   'revision',COALESCE(grant_row.revision,0),'shared',grant_row.garment_id IS NOT NULL AND grant_row.revoked_at IS NULL,
   'values',COALESCE(grant_row.values,'{}'),'sharedAt',grant_row.shared_at);
END $$;

REVOKE ALL ON FUNCTION public.market_measurement_share(uuid,uuid,uuid,jsonb,text),
 public.market_measurement_view(uuid,uuid,uuid,uuid) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.market_measurement_share(uuid,uuid,uuid,jsonb,text),
   public.market_measurement_view(uuid,uuid,uuid,uuid) TO tailorpath_api;
 END IF;
END
$migration$;

CREATE FUNCTION public.market_measurement_record(p_actor uuid,p_org uuid,p_order uuid,p_garment uuid,p_key uuid,p_version integer,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid; grant_row public.marketplace_measurement_grants; o public.tailoring_orders;
 g public.tailoring_order_items; saved jsonb; cached jsonb; scope text:='marketplace.measurements.record:'||p_org;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.measurements');
 IF b IS NULL THEN RAISE insufficient_privilege; END IF;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('orderId',p_order,'garmentId',p_garment,'version',p_version));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT * INTO o FROM public.tailoring_orders WHERE id=p_order AND tailor_business_id=b FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO g FROM public.tailoring_order_items WHERE id=p_garment AND tailoring_order_id=p_order FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO grant_row FROM public.marketplace_measurement_grants WHERE order_id=p_order AND garment_id=p_garment FOR UPDATE;
 IF NOT FOUND OR grant_row.revoked_at IS NOT NULL OR g.item_status<>'measurement_pending' OR g.version<>p_version THEN
    RAISE EXCEPTION 'Refresh the garment and its measurement grant before recording.' USING ERRCODE='TP409'; END IF;
 saved:=public.studio_measurement_save(p_actor,p_org,o.tailor_customer_id,NULL,p_key,
   jsonb_build_object('templateId',grant_row.template_id,'unit',grant_row.unit,'values',grant_row.values,
     'label','Customer-shared garment measurements','measuredOn',grant_row.shared_at::date,'changeNote','Customer consent recorded'),p_request);
 IF saved IS NULL THEN RETURN NULL; END IF;
 saved:=public.studio_garment_update(p_actor,p_org,p_order,p_garment,
   jsonb_build_object('version',p_version,'stage','confirmed','measurementVersionId',saved->>'versionId'),p_request);
 IF saved IS NULL THEN RAISE insufficient_privilege; END IF;
 RETURN public.commerce_end_command(p_actor,scope,p_key,saved);
END $$;
REVOKE ALL ON FUNCTION public.market_measurement_record(uuid,uuid,uuid,uuid,uuid,integer,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.market_measurement_record(uuid,uuid,uuid,uuid,uuid,integer,text) TO tailorpath_api;
 END IF;
END
$migration$;
