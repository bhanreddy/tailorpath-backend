ALTER TABLE public.tailor_businesses ADD COLUMN studio_settings jsonb NOT NULL DEFAULT '{}';
ALTER TABLE public.tailor_customers ADD COLUMN version int NOT NULL DEFAULT 1,ADD COLUMN locality text,ADD COLUMN preferences jsonb NOT NULL DEFAULT '{}';
ALTER TABLE public.measurement_templates ADD COLUMN template_version int NOT NULL DEFAULT 1;
ALTER TABLE public.customer_measurements ADD COLUMN measured_on date;
ALTER TABLE public.measurement_versions ADD COLUMN template_snapshot jsonb,ADD COLUMN measured_on date,ADD COLUMN notes text;
ALTER TABLE public.customer_measurements DROP CONSTRAINT customer_measurements_unit_check;
ALTER TABLE public.measurement_versions DROP CONSTRAINT measurement_versions_unit_check;
ALTER TABLE public.measurement_templates DROP CONSTRAINT measurement_templates_unit_check;
ALTER TABLE public.tailor_businesses DROP CONSTRAINT tailor_businesses_default_measurement_unit_check;
ALTER TABLE public.customer_measurements ADD CHECK(unit IN ('in','cm','mm'));
ALTER TABLE public.measurement_versions ADD CHECK(unit IN ('in','cm','mm'));
ALTER TABLE public.measurement_templates ADD CHECK(unit IN ('in','cm','mm'));
ALTER TABLE public.tailor_businesses ADD CHECK(default_measurement_unit IN ('in','cm','mm'));
CREATE INDEX studio_customer_cursor ON public.tailor_customers(tailor_business_id,id) WHERE deleted_at IS NULL;
CREATE INDEX studio_templates_scope ON public.measurement_templates(tailor_business_id,garment_type_id,id);
CREATE INDEX studio_measurement_versions_cursor ON public.measurement_versions(measurement_id,id);

INSERT INTO public.permissions(code,domain,description)
SELECT 'studio.'||name,'studio','Tailor Studio '||name FROM unnest(ARRAY['customers','measurements','orders','production','assignments','calendar','inventory','finance','settings','designs']) name
ON CONFLICT DO NOTHING;
INSERT INTO public.organization_permissions(member_role,permission_code) VALUES
 ('manager','studio.customers'),('manager','studio.measurements'),('manager','studio.orders'),('manager','studio.production'),
 ('manager','studio.assignments'),('manager','studio.calendar'),('manager','studio.inventory'),('manager','studio.designs'),
 ('cutter','studio.measurements'),('cutter','studio.production'),('cutter','studio.designs'),('tailor','studio.production'),
 ('staff','studio.production'),('dispatch','studio.calendar'),('dispatch','studio.orders'),('accountant','studio.finance'),('buyer','studio.inventory')
ON CONFLICT DO NOTHING;

CREATE FUNCTION public.studio_business(p_actor uuid,p_org uuid,p_permission text)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid;
BEGIN
 IF p_org IS NULL OR NOT public.app_is_org_member(p_actor,p_org) OR NOT EXISTS(SELECT 1 FROM public.organizations o
  WHERE o.id=p_org AND o.org_type IN ('tailor_business','boutique') AND o.verification_status='approved' AND o.is_active) THEN
  RAISE insufficient_privilege;
 END IF;
 IF p_permission IS NOT NULL AND NOT public.identity_org_permission(p_actor,p_org,p_permission) THEN RAISE insufficient_privilege; END IF;
 SELECT id INTO business FROM public.tailor_businesses WHERE organization_id=p_org;
 RETURN business;
END $$;

CREATE FUNCTION public.studio_settings(p_actor uuid,p_org uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business public.tailor_businesses;
BEGIN
 PERFORM public.studio_business(p_actor,p_org,'studio.settings');
 INSERT INTO public.tailor_businesses(organization_id,business_name,city,pin_code,default_measurement_unit,invoice_prefix,studio_settings)
 VALUES(p_org,p_data->>'name',p_data->>'city',p_data->>'pin',p_data->>'unit',p_data->>'invoicePrefix',p_data-'name'-'city'-'pin'-'unit'-'invoicePrefix')
 ON CONFLICT(organization_id) DO UPDATE SET business_name=EXCLUDED.business_name,city=EXCLUDED.city,pin_code=EXCLUDED.pin_code,
  default_measurement_unit=EXCLUDED.default_measurement_unit,invoice_prefix=EXCLUDED.invoice_prefix,studio_settings=EXCLUDED.studio_settings
 RETURNING * INTO business;
 PERFORM public.identity_audit(p_actor,'studio.settings.saved','tailor_business',business.id,p_request);
 RETURN jsonb_build_object('id',business.id);
END $$;

CREATE FUNCTION public.studio_customer_save(p_actor uuid,p_org uuid,p_id uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; customer public.tailor_customers; cached jsonb; scope text;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.customers');
 IF business IS NULL THEN RAISE EXCEPTION 'Complete the Studio business settings first.' USING ERRCODE='TP409'; END IF;
 scope:='studio.customer:'||p_org;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p_data||jsonb_build_object('customerId',p_id));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 IF p_id IS NULL THEN
  INSERT INTO public.tailor_customers(tailor_business_id,full_name,phone_e164,email,locality,notes,preferences)
  VALUES(business,p_data->>'name',p_data->>'phone',p_data->>'email',p_data->>'locality',p_data->>'notes',COALESCE(p_data->'preferences','{}'))
  RETURNING * INTO customer;
 ELSE
  SELECT * INTO customer FROM public.tailor_customers WHERE id=p_id AND tailor_business_id=business FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF customer.version IS DISTINCT FROM (p_data->>'version')::int OR customer.deleted_at IS NOT NULL THEN
   RAISE EXCEPTION 'Customer record changed. Refresh to continue.' USING ERRCODE='TP409'; END IF;
  IF p_data->>'action'='archive' THEN
   UPDATE public.tailor_customers SET deleted_at=now(),version=version+1 WHERE id=p_id RETURNING * INTO customer;
  ELSE
   UPDATE public.tailor_customers SET full_name=p_data->>'name',phone_e164=p_data->>'phone',email=p_data->>'email',
    locality=p_data->>'locality',notes=p_data->>'notes',preferences=COALESCE(p_data->'preferences','{}'),version=version+1
   WHERE id=p_id RETURNING * INTO customer;
  END IF;
 END IF;
 PERFORM public.identity_audit(p_actor,'studio.customer.saved','tailor_customer',customer.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',customer.id,'version',customer.version));
END $$;

CREATE FUNCTION public.studio_measurement_microns(p_value text,p_unit text)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE SET search_path=pg_catalog,public AS $$
DECLARE fraction text[]; amount numeric; denominator int;
BEGIN
 IF p_value ~ '^[0-9]{1,4}([.][0-9]{1,4})?$' THEN amount:=p_value::numeric;
 ELSIF p_unit='in' THEN
  fraction:=regexp_match(p_value,'^(?:([0-9]{1,3}) )?([0-9]{1,2})/([0-9]{1,2})$');
  IF fraction IS NULL THEN RAISE invalid_parameter_value; END IF;
  denominator:=fraction[3]::int;
  IF denominator NOT IN (2,4,8,16,32,64) OR fraction[2]::int>=denominator THEN RAISE invalid_parameter_value; END IF;
  amount:=COALESCE(fraction[1]::int,0)+fraction[2]::numeric/denominator;
 ELSE RAISE invalid_parameter_value;
 END IF;
 RETURN amount*CASE p_unit WHEN 'in' THEN 25400 WHEN 'cm' THEN 10000 WHEN 'mm' THEN 1000 END;
END $$;

CREATE FUNCTION public.studio_save_template(p_actor uuid,p_org uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; template uuid; revision int; previous public.measurement_templates;
BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.measurements');
 IF business IS NULL THEN RAISE EXCEPTION 'Set up the business before creating templates.' USING ERRCODE='TP409'; END IF;
 IF p_data->>'previousId' IS NOT NULL THEN
  SELECT * INTO previous FROM public.measurement_templates WHERE id=(p_data->>'previousId')::uuid
   AND tailor_business_id=business AND garment_type_id=(p_data->>'garmentTypeId')::uuid;
  IF NOT FOUND THEN RETURN NULL; END IF;
 END IF;
 revision:=COALESCE(previous.template_version,0)+1;
 INSERT INTO public.measurement_templates(tailor_business_id,garment_type_id,name,fields,unit,template_version)
 VALUES(business,(p_data->>'garmentTypeId')::uuid,p_data->>'name',p_data->'fields',p_data->>'unit',revision) RETURNING id INTO template;
 PERFORM public.identity_audit(p_actor,'studio.template.created','measurement_template',template,p_request);
 RETURN jsonb_build_object('id',template,'version',revision);
END $$;

CREATE FUNCTION public.studio_measurement_save(p_actor uuid,p_org uuid,p_customer uuid,p_id uuid,p_key uuid,p jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; measurement public.customer_measurements; template public.measurement_templates; f jsonb; values_snapshot jsonb:='{}';
 entered text; measure_unit text:=p->>'unit'; value_microns numeric; rid uuid; revision int; cached jsonb; scope text;
 BEGIN
 business:=public.studio_business(p_actor,p_org,'studio.measurements');
 scope:='studio.measurement:'||p_org;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('customerId',p_customer,'measurementId',p_id));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.tailor_customers WHERE id=p_customer AND tailor_business_id=business AND deleted_at IS NULL) THEN RETURN NULL; END IF;
 SELECT * INTO template FROM public.measurement_templates WHERE id=(p->>'templateId')::uuid AND (tailor_business_id=business OR (is_system AND tailor_business_id IS NULL));
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_object_keys(p->'values') k WHERE NOT EXISTS(SELECT 1 FROM jsonb_array_elements(template.fields) e WHERE e->>'key'=k))
 THEN RAISE EXCEPTION 'The template does not contain one or more fields.' USING ERRCODE='22023'; END IF;
 FOR f IN SELECT value FROM jsonb_array_elements(template.fields) LOOP
  entered:=p->'values'->>(f->>'key');
  IF entered IS NULL THEN
   IF COALESCE((f->>'required')::boolean,false) THEN RAISE EXCEPTION 'Complete every required measurement.' USING ERRCODE='22023'; END IF;
   CONTINUE;
  END IF;
  value_microns:=public.studio_measurement_microns(entered,measure_unit);
  IF value_microns IS NULL OR value_microns<=0 OR value_microns<public.studio_measurement_microns(f->>'min',template.unit)
   OR value_microns>public.studio_measurement_microns(f->>'max',template.unit) THEN RAISE EXCEPTION 'A measurement is outside its template range.' USING ERRCODE='22023'; END IF;
  values_snapshot:=values_snapshot||jsonb_build_object(f->>'key',jsonb_build_object('value',entered,'unit',measure_unit,'microns',trim_scale(value_microns)::text));
 END LOOP;
 IF p_id IS NULL THEN
  INSERT INTO public.customer_measurements(tailor_business_id,tailor_customer_id,garment_type_id,template_id,label,unit,values,notes,measured_by,measured_on)
  VALUES(business,p_customer,template.garment_type_id,template.id,p->>'label',measure_unit,values_snapshot,p->>'notes',p_actor,(p->>'measuredOn')::date)
  RETURNING * INTO measurement;
 ELSE
  SELECT * INTO measurement FROM public.customer_measurements WHERE id=p_id AND tailor_business_id=business AND tailor_customer_id=p_customer FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF measurement.current_version IS DISTINCT FROM (p->>'version')::int OR measurement.garment_type_id<>template.garment_type_id THEN
   RAISE EXCEPTION 'The measurement record changed or uses another garment template.' USING ERRCODE='TP409'; END IF;
  UPDATE public.customer_measurements SET current_version=current_version+1,template_id=template.id,label=p->>'label',unit=measure_unit,
    values=values_snapshot,notes=p->>'notes',measured_by=p_actor,measured_on=(p->>'measuredOn')::date WHERE id=p_id RETURNING * INTO measurement;
 END IF;
 revision:=measurement.current_version;
 INSERT INTO public.measurement_versions(measurement_id,version_number,unit,values,change_notes,recorded_by,template_snapshot,measured_on,notes)
 VALUES(measurement.id,revision,measure_unit,values_snapshot,p->>'changeNote',p_actor,
   jsonb_build_object('id',template.id,'version',template.template_version,'name',template.name,'fields',template.fields,'unit',template.unit),
   measurement.measured_on,measurement.notes) RETURNING id INTO rid;
 PERFORM public.identity_audit(p_actor,'studio.measurement.versioned','measurement_version',rid,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',measurement.id,'versionId',rid,'version',revision));
END $$;

CREATE TRIGGER trg_studio_measurement_version_immutable BEFORE UPDATE OR DELETE ON public.measurement_versions
 FOR EACH ROW WHEN(OLD.template_snapshot IS NOT NULL) EXECUTE FUNCTION public.prevent_immutable_mutation();
ALTER TABLE public.measurement_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.measurement_templates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tailor_businesses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tailor_customers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_measurements ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.tailor_businesses,public.tailor_customers,public.customer_measurements,public.measurement_versions,public.measurement_templates FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.studio_business(uuid,uuid,text),public.studio_settings(uuid,uuid,jsonb,text),
 public.studio_customer_save(uuid,uuid,uuid,uuid,jsonb,text),public.studio_measurement_microns(text,text),
 public.studio_save_template(uuid,uuid,jsonb,text),public.studio_measurement_save(uuid,uuid,uuid,uuid,uuid,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.tailor_businesses,public.tailor_customers,public.customer_measurements,public.measurement_versions,public.measurement_templates,
   public.garment_types TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.studio_business(uuid,uuid,text),public.studio_settings(uuid,uuid,jsonb,text),
   public.studio_customer_save(uuid,uuid,uuid,uuid,jsonb,text),public.studio_save_template(uuid,uuid,jsonb,text),
   public.studio_measurement_save(uuid,uuid,uuid,uuid,uuid,jsonb,text) TO tailorpath_api;
 END IF;
END $$;
