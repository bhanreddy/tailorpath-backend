-- Keep the original CAD schema and preserve its historical project rows.
UPDATE public.pattern_template_versions SET verification_status='experimental',verified_at=NULL,verified_by_pattern_maker=NULL
WHERE template_id IN (SELECT id FROM public.pattern_templates WHERE code IN ('princess_blouse_v1','straight_kurti_v1','basic_sleeve_v1'))
  AND verification_status='verified';

INSERT INTO public.pattern_templates(code,name,garment_category,description)
VALUES ('geometry_reference','Reference Panels','other','Analytic CAD evaluation fixture.')
ON CONFLICT (code) DO NOTHING;
INSERT INTO public.pattern_template_versions(template_id,version_number,canonical_unit,formula_spec_version,piece_definitions)
SELECT id,1,'mm','geometry_reference@1','["curved_panel","straight_panel"]'::jsonb
FROM public.pattern_templates WHERE code='geometry_reference' ON CONFLICT DO NOTHING;

INSERT INTO public.permissions(code,domain,description)
VALUES ('cad.projects.read','cad','Read CAD projects in the workspace'),
       ('cad.projects.write','cad','Save CAD projects in the workspace')
ON CONFLICT DO NOTHING;
INSERT INTO public.organization_permissions(member_role,permission_code) VALUES
 ('manager','cad.projects.read'),('manager','cad.projects.write'),
 ('cutter','cad.projects.read'),('cutter','cad.projects.write')
ON CONFLICT DO NOTHING;

ALTER TABLE public.cad_projects DROP CONSTRAINT cad_projects_display_unit_check;
ALTER TABLE public.cad_projects ADD CHECK(display_unit IN ('mm','cm','in'));
ALTER TABLE public.cad_project_versions
 ADD COLUMN parent_version_id uuid REFERENCES public.cad_project_versions(id),
 ADD COLUMN engine_version text,
 ADD COLUMN template_version_id uuid REFERENCES public.pattern_template_versions(id),
 ADD COLUMN revision_content jsonb,
 ADD COLUMN content_checksum text,
 ADD CONSTRAINT cad_revision_content_valid CHECK (
  revision_content IS NULL OR (
   engine_version IS NOT NULL AND template_version_id IS NOT NULL AND content_checksum IS NOT NULL
   AND content_checksum ~ '^[0-9a-f]{64}$'
   AND jsonb_typeof(revision_content)='object' AND octet_length(revision_content::text)<=262144
   AND revision_content#>>'{document,engineVersion}' IS NOT DISTINCT FROM engine_version
   AND revision_content#>>'{document,unit}' IS NOT DISTINCT FROM 'mm'
   AND revision_content#>>'{document,productionEligible}' IS NOT DISTINCT FROM 'false'
  )
 );
CREATE TRIGGER cad_revision_immutable BEFORE UPDATE OR DELETE ON public.cad_project_versions
 FOR EACH ROW WHEN(OLD.revision_content IS NOT NULL) EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE INDEX cad_business_project_cursor ON public.cad_projects(tailor_business_id,id) WHERE deleted_at IS NULL;
CREATE INDEX cad_personal_project_cursor ON public.cad_projects(owner_user_id,id)
 WHERE deleted_at IS NULL AND tailor_business_id IS NULL;

ALTER TABLE public.cad_projects ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cad_project_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cad_pattern_pieces ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cad_exports ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS cad_projects_owner_or_org ON public.cad_projects;
REVOKE ALL ON public.cad_projects,public.cad_project_versions,public.cad_pattern_pieces,public.cad_exports
 FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.cad_workspace(p_actor uuid,p_org uuid,p_permission text)
RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid;
BEGIN
 IF p_org IS NULL THEN RETURN NULL; END IF;
 business:=public.studio_business(p_actor,p_org,p_permission);
 IF business IS NULL THEN RAISE insufficient_privilege; END IF;
 RETURN business;
END $$;

CREATE FUNCTION public.cad_save_reference(p_actor uuid,p_org uuid,p_project uuid,p_parent uuid,p_key uuid,
 p_request_body jsonb,p_revision jsonb,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; project public.cad_projects; parent public.cad_project_versions; result jsonb;
 next_version int; template uuid; revision uuid; checksum text; scope text;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 scope:='cad.save.'||COALESCE(p_org::text,'personal')||'.'||COALESCE(p_project::text,'new');
 result:=public.commerce_begin_command(p_actor,scope,p_key,p_request_body);
 IF result IS NOT NULL THEN RETURN result; END IF;
 SELECT v.id INTO STRICT template FROM public.pattern_template_versions v JOIN public.pattern_templates t ON v.template_id=t.id
 WHERE t.code='geometry_reference' AND t.is_active AND v.version_number=1 AND v.verification_status='experimental';
 IF p_project IS NULL THEN
  INSERT INTO public.cad_projects(owner_user_id,tailor_business_id,template_version_id,title,display_unit)
  VALUES(p_actor,business,template,p_request_body->>'title','mm') RETURNING * INTO project;
  next_version:=1;
 ELSE
  SELECT * INTO project FROM public.cad_projects p
   WHERE p.id=p_project AND p.deleted_at IS NULL AND p.template_version_id=template
   AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
   FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT * INTO parent FROM public.cad_project_versions WHERE cad_project_id=project.id AND version_number=project.current_version;
  IF parent.id IS DISTINCT FROM p_parent THEN
   RAISE EXCEPTION 'The project changed. Reopen its latest revision before saving.' USING ERRCODE='TP409';
  END IF;
  next_version:=project.current_version+1;
  UPDATE public.cad_projects SET current_version=next_version WHERE id=project.id;
 END IF;
 checksum:=encode(sha256(convert_to(p_revision::text,'UTF8')),'hex');
 INSERT INTO public.cad_project_versions(cad_project_id,version_number,measurements_cm,adjustments,created_by,parent_version_id,
  engine_version,template_version_id,revision_content,content_checksum)
 VALUES(project.id,next_version,'{}','{}',p_actor,parent.id,p_revision#>>'{document,engineVersion}',template,p_revision,checksum)
 RETURNING id INTO revision;
 PERFORM public.identity_audit(p_actor,'cad.revision.saved','cad_project_version',revision,p_request_id);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object(
  'id',project.id,'revisionId',revision,'checksum',checksum,'version',next_version));
END $$;

CREATE FUNCTION public.cad_archive_project(p_actor uuid,p_org uuid,p_project uuid,p_key uuid,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; result jsonb; scope text:='cad.archive.'||COALESCE(p_org::text,'personal')||'.'||p_project;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 result:=public.commerce_begin_command(p_actor,scope,p_key,'{}');
 IF result IS NOT NULL THEN RETURN result; END IF;
 UPDATE public.cad_projects p SET deleted_at=now() WHERE p.id=p_project AND p.deleted_at IS NULL
  AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business);
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'cad.project.archived','cad_project',p_project,p_request_id);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',p_project));
END $$;

REVOKE ALL ON FUNCTION public.cad_workspace(uuid,uuid,text),public.cad_save_reference(uuid,uuid,uuid,uuid,uuid,jsonb,jsonb,text),
 public.cad_archive_project(uuid,uuid,uuid,uuid,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.cad_projects,public.cad_project_versions TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.cad_workspace(uuid,uuid,text),public.cad_save_reference(uuid,uuid,uuid,uuid,uuid,jsonb,jsonb,text),
   public.cad_archive_project(uuid,uuid,uuid,uuid,text) TO tailorpath_api;
  CREATE POLICY cad_projects_api ON public.cad_projects FOR SELECT TO tailorpath_api USING (true);
  CREATE POLICY cad_revisions_api ON public.cad_project_versions FOR SELECT TO tailorpath_api USING (true);
 END IF;
END $$;
