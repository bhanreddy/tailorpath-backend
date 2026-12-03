INSERT INTO public.permissions(code,domain,description) VALUES
 ('cad.templates.author','cad','Author and submit CAD evaluation template versions'),
 ('cad.templates.review','cad','Review, publish and withdraw CAD evaluation template versions')
ON CONFLICT DO NOTHING;
INSERT INTO public.role_permissions(role_id,permission_id)
 SELECT r.id,p.id FROM public.roles r CROSS JOIN public.permissions p
 WHERE (r.code='admin' AND p.code='cad.templates.author')
    OR (r.code='super_admin' AND p.code IN ('cad.templates.author','cad.templates.review'))
ON CONFLICT DO NOTHING;

ALTER TABLE public.pattern_template_versions
 ADD COLUMN definition jsonb,
 ADD COLUMN reference_cases jsonb,
 ADD COLUMN review_state text CHECK(review_state IN ('draft','submitted','approved','published','withdrawn','deprecated')),
 ADD COLUMN authored_by uuid REFERENCES public.profiles(id),
 ADD COLUMN reviewed_by uuid REFERENCES public.profiles(id),
 ADD COLUMN review_evidence jsonb,
 ADD COLUMN reviewed_at timestamptz,
 ADD COLUMN published_at timestamptz,
 ADD CONSTRAINT cad_template_definition_guard CHECK(definition IS NULL OR
  (canonical_unit='mm' AND verification_status IN ('experimental','deprecated') AND review_state IS NOT NULL
   AND authored_by IS NOT NULL AND jsonb_typeof(definition)='object' AND jsonb_typeof(reference_cases)='array'
   AND octet_length(definition::text)<=131072 AND octet_length(reference_cases::text)<=65536
   AND ((reviewed_by IS NULL AND reviewed_at IS NULL) OR (reviewed_by<>authored_by AND reviewed_at IS NOT NULL))));

CREATE FUNCTION public.cad_freeze_template_definition()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.definition IS DISTINCT FROM OLD.definition OR NEW.reference_cases IS DISTINCT FROM OLD.reference_cases
    OR NEW.template_id IS DISTINCT FROM OLD.template_id OR NEW.version_number IS DISTINCT FROM OLD.version_number
    OR NEW.authored_by IS DISTINCT FROM OLD.authored_by OR NEW.formula_spec_version IS DISTINCT FROM OLD.formula_spec_version
    OR NEW.canonical_unit IS DISTINCT FROM OLD.canonical_unit OR NEW.piece_definitions IS DISTINCT FROM OLD.piece_definitions
    OR (OLD.reviewed_by IS NOT NULL AND (NEW.reviewed_by IS DISTINCT FROM OLD.reviewed_by
      OR NEW.review_evidence IS DISTINCT FROM OLD.review_evidence OR NEW.reviewed_at IS DISTINCT FROM OLD.reviewed_at))
 THEN RAISE EXCEPTION 'Create a new version for drafting or evidence changes.' USING ERRCODE='TP409';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER cad_template_definition_immutable BEFORE UPDATE ON public.pattern_template_versions
 FOR EACH ROW WHEN(OLD.definition IS NOT NULL) EXECUTE FUNCTION public.cad_freeze_template_definition();
CREATE TRIGGER cad_template_version_no_delete BEFORE DELETE ON public.pattern_template_versions
 FOR EACH ROW WHEN(OLD.definition IS NOT NULL) EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE FUNCTION public.cad_author_template(p_actor uuid,p_definition jsonb,p_cases jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE family public.pattern_templates; version_id uuid; number int:=(p_definition->>'version')::int;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'cad.templates.author') THEN RAISE insufficient_privilege; END IF;
 INSERT INTO public.pattern_templates(code,name,garment_category,description,is_active)
 VALUES(p_definition->>'id',p_definition->>'name',p_definition->>'category',p_definition->>'method',false)
 ON CONFLICT (code) DO NOTHING;
 SELECT * INTO family FROM public.pattern_templates WHERE code=p_definition->>'id' FOR UPDATE;
 IF family.code IN ('geometry_reference','princess_blouse_v1','straight_kurti_v1','basic_sleeve_v1','classic_shirt_v1')
    OR family.garment_category<>p_definition->>'category' THEN RAISE invalid_parameter_value; END IF;
 IF number<>(SELECT COALESCE(max(version_number),0)+1 FROM public.pattern_template_versions WHERE template_id=family.id) THEN
  RAISE EXCEPTION 'Use the next template version number.' USING ERRCODE='TP409';
 END IF;
 INSERT INTO public.pattern_template_versions(template_id,version_number,canonical_unit,formula_spec_version,piece_definitions,
  definition,reference_cases,review_state,authored_by)
 VALUES(family.id,number,'mm',family.code||'@'||number,p_definition->'pieces',p_definition,p_cases,'draft',p_actor)
 RETURNING id INTO version_id;
 PERFORM public.identity_audit(p_actor,'cad.template.authored','pattern_template_version',version_id,p_request);
 RETURN jsonb_build_object('id',version_id,'state','draft','version',number);
END $$;

CREATE FUNCTION public.cad_transition_template(p_actor uuid,p_version uuid,p_action text,p_evidence jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE prior public.pattern_template_versions; next text;
BEGIN
 IF NOT public.identity_has_permission(p_actor,CASE WHEN p_action='submit-review' THEN 'cad.templates.author' ELSE 'cad.templates.review' END)
 THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO prior FROM public.pattern_template_versions WHERE id=p_version AND definition IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 CASE p_action
 WHEN 'submit-review' THEN
  IF prior.authored_by<>p_actor THEN RAISE insufficient_privilege; END IF;
  IF prior.review_state='draft' THEN next:='submitted'; END IF;
 WHEN 'approve' THEN
  IF prior.authored_by=p_actor THEN RAISE insufficient_privilege; END IF;
  IF prior.review_state='submitted' AND jsonb_typeof(p_evidence)='object' THEN next:='approved'; END IF;
 WHEN 'publish' THEN
  IF prior.review_state='approved' THEN next:='published'; END IF;
 WHEN 'withdraw' THEN
  IF prior.review_state='published' THEN next:='withdrawn'; END IF;
 WHEN 'deprecate' THEN
  IF prior.review_state IN ('published','withdrawn') THEN next:='deprecated'; END IF;
 ELSE RAISE invalid_parameter_value;
 END CASE;
 IF next IS NULL THEN RAISE EXCEPTION 'This template version cannot make the requested transition.' USING ERRCODE='TP409'; END IF;
 UPDATE public.pattern_template_versions SET review_state=next,
  verification_status=CASE WHEN next='deprecated' THEN 'deprecated' ELSE verification_status END,
  reviewed_by=CASE WHEN next='approved' THEN p_actor ELSE reviewed_by END,
  review_evidence=CASE WHEN next='approved' THEN p_evidence ELSE review_evidence END,
  reviewed_at=CASE WHEN next='approved' THEN now() ELSE reviewed_at END,
  published_at=CASE WHEN next='published' THEN now() ELSE published_at END
 WHERE id=p_version;
 PERFORM public.identity_audit(p_actor,'cad.template.'||next,'pattern_template_version',p_version,p_request);
 RETURN jsonb_build_object('id',p_version,'state',next,'version',prior.version_number);
END $$;

ALTER TABLE public.pattern_template_versions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pattern_template_versions FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.cad_author_template(uuid,jsonb,jsonb,text),public.cad_transition_template(uuid,uuid,text,jsonb,text)
 FROM PUBLIC,anon,authenticated;
CREATE INDEX cad_template_publication_cursor ON public.pattern_template_versions(id) WHERE review_state='published';
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.pattern_template_versions TO tailorpath_api;
  CREATE POLICY cad_template_versions_api ON public.pattern_template_versions FOR SELECT TO tailorpath_api USING (true);
  GRANT EXECUTE ON FUNCTION public.cad_author_template(uuid,jsonb,jsonb,text),public.cad_transition_template(uuid,uuid,text,jsonb,text) TO tailorpath_api;
 END IF;
END $$;
