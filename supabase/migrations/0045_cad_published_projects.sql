ALTER TABLE public.cad_projects ADD COLUMN cad_garment_id uuid REFERENCES public.tailoring_order_items(id);
CREATE INDEX cad_projects_garment ON public.cad_projects(cad_garment_id,id) WHERE deleted_at IS NULL;

-- Linked geometry contains captured measurements. Require both Studio permissions in
-- addition to the CAD workspace permission, including on export and marker reads.
CREATE FUNCTION public.cad_project_source_access(p_actor uuid,p_business uuid,p_garment uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT p_garment IS NULL OR EXISTS (
  SELECT 1 FROM public.tailor_businesses b WHERE b.id=p_business
  AND public.identity_org_permission(p_actor,b.organization_id,'studio.orders')
  AND public.identity_org_permission(p_actor,b.organization_id,'studio.measurements')
 )
$$;

CREATE FUNCTION public.cad_studio_source(p_actor uuid,p_org uuid,p_order uuid,p_garment uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; source jsonb;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 IF business IS NULL OR NOT public.cad_project_source_access(p_actor,business,p_garment)
 THEN RAISE insufficient_privilege; END IF;
 SELECT jsonb_build_object('orderId',o.id,'garmentId',g.id,'garmentTypeId',g.garment_type_id,'measurement',g.measurement_snapshot)
 INTO source FROM public.tailoring_orders o JOIN public.tailoring_order_items g ON g.tailoring_order_id=o.id
 WHERE o.id=p_order AND o.tailor_business_id=business AND g.id=p_garment
 AND o.commercial_snapshot IS NOT NULL AND o.status NOT IN ('draft','cancelled')
 AND g.item_status NOT IN ('draft','measurement_pending','cancelled')
 AND g.measurement_snapshot#>>'{template,id}' IS NOT NULL AND g.measurement_snapshot->>'revisionId' IS NOT NULL;
 RETURN source;
END $$;

CREATE FUNCTION public.cad_save_pattern(p_actor uuid,p_org uuid,p_project uuid,p_parent uuid,p_key uuid,
 p_template uuid,p_request_body jsonb,p_revision jsonb,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; project public.cad_projects; parent public.cad_project_versions; response jsonb;
 next_version int; template public.pattern_template_versions; family_code text; new_id uuid; checksum text;
 source jsonb:=p_revision#>'{snapshot,studio}'; order_id uuid; garment_id uuid; current_source jsonb; command_scope text;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 IF p_project IS NOT NULL THEN
  SELECT * INTO project FROM public.cad_projects p WHERE p.id=p_project AND p.deleted_at IS NULL
   AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
   AND public.cad_project_source_access(p_actor,p.tailor_business_id,p.cad_garment_id) FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
 END IF;
 command_scope:='cad.save.'||COALESCE(p_org::text,'personal')||'.'||COALESCE(p_project::text,'new');
 response:=public.commerce_begin_command(p_actor,command_scope,p_key,p_request_body);
 IF response IS NOT NULL THEN RETURN response; END IF;

 SELECT v.* INTO template FROM public.pattern_template_versions v JOIN public.pattern_templates t ON t.id=v.template_id
 WHERE (p_template IS NOT NULL AND v.id=p_template AND v.review_state='published')
    OR (p_template IS NULL AND t.code='geometry_reference' AND t.is_active AND v.version_number=1)
 FOR SHARE OF v;
 IF NOT FOUND THEN RAISE EXCEPTION 'This template version is unavailable for new drafting.' USING ERRCODE='TP409'; END IF;
 SELECT code INTO family_code FROM public.pattern_templates WHERE id=template.template_id;
 IF p_revision#>>'{document,template,id}' IS DISTINCT FROM family_code
 OR p_revision#>>'{document,template,version}' IS DISTINCT FROM template.version_number::text
 THEN RAISE invalid_parameter_value; END IF;

 IF source IS NOT NULL THEN
  order_id:=(source->>'orderId')::uuid; garment_id:=(source->>'garmentId')::uuid;
  IF order_id IS NULL OR garment_id IS NULL
   OR NOT public.cad_project_source_access(p_actor,business,garment_id)
   OR template.definition#>>'{studioMapping,garmentTypeId}' IS DISTINCT FROM source->>'garmentTypeId'
   OR template.definition#>>'{studioMapping,measurementTemplateId}' IS DISTINCT FROM source->>'measurementTemplateId'
   OR template.definition#>>'{studioMapping,measurementTemplateVersion}' IS DISTINCT FROM source->>'measurementTemplateVersion'
  THEN RAISE insufficient_privilege; END IF;
 END IF;

 IF p_project IS NULL THEN
  IF source IS NOT NULL THEN
   current_source:=public.cad_studio_source(p_actor,p_org,order_id,garment_id);
   IF current_source#>>'{measurement,revisionId}' IS DISTINCT FROM source->>'revisionId'
   THEN RAISE EXCEPTION 'Reopen the confirmed garment and select its pinned measurement.' USING ERRCODE='TP409'; END IF;
  END IF;
  INSERT INTO public.cad_projects(owner_user_id,tailor_business_id,tailoring_order_id,cad_garment_id,template_version_id,title,display_unit)
  VALUES(p_actor,business,order_id,garment_id,template.id,p_request_body->>'title','mm') RETURNING * INTO project;
  next_version:=1;
 ELSE
  SELECT * INTO parent FROM public.cad_project_versions WHERE cad_project_id=project.id AND version_number=project.current_version;
  IF parent.id IS DISTINCT FROM p_parent THEN
   RAISE EXCEPTION 'The project changed. Reopen its latest revision before saving.' USING ERRCODE='TP409';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.pattern_template_versions v WHERE v.id=project.template_version_id AND v.template_id=template.template_id)
    OR (p_template IS NULL AND project.template_version_id<>template.id) THEN
   RAISE EXCEPTION 'Select a version in this project’s template family.' USING ERRCODE='TP409';
  END IF;
  IF project.cad_garment_id IS DISTINCT FROM garment_id
    OR parent.revision_content#>'{snapshot,studio}' IS DISTINCT FROM source THEN
   RAISE EXCEPTION 'The pinned Studio measurement must be preserved.' USING ERRCODE='TP409';
  END IF;
  next_version:=project.current_version+1;
  UPDATE public.cad_projects SET current_version=next_version,template_version_id=template.id WHERE id=project.id;
 END IF;

 checksum:=encode(sha256(convert_to(p_revision::text,'UTF8')),'hex');
 INSERT INTO public.cad_project_versions(cad_project_id,version_number,measurements_cm,adjustments,created_by,parent_version_id,
  engine_version,template_version_id,revision_content,content_checksum)
 VALUES(project.id,next_version,'{}','{}',p_actor,parent.id,p_revision#>>'{document,engineVersion}',template.id,p_revision,checksum)
 RETURNING id INTO new_id;
 PERFORM public.identity_audit(p_actor,'cad.revision.saved','cad_project_version',new_id,p_request_id);
 RETURN public.commerce_end_command(p_actor,command_scope,p_key,jsonb_build_object(
  'id',project.id,'revisionId',new_id,'checksum',checksum,'version',next_version));
END $$;

CREATE OR REPLACE FUNCTION public.cad_save_reference(p_actor uuid,p_org uuid,p_project uuid,p_parent uuid,p_key uuid,
 p_request_body jsonb,p_revision jsonb,p_request_id text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT public.cad_save_pattern(p_actor,p_org,p_project,p_parent,p_key,NULL,p_request_body,p_revision,p_request_id)
$$;

REVOKE ALL ON FUNCTION public.cad_project_source_access(uuid,uuid,uuid),public.cad_studio_source(uuid,uuid,uuid,uuid),
 public.cad_save_pattern(uuid,uuid,uuid,uuid,uuid,uuid,jsonb,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.cad_project_source_access(uuid,uuid,uuid),public.cad_studio_source(uuid,uuid,uuid,uuid),
   public.cad_save_pattern(uuid,uuid,uuid,uuid,uuid,uuid,jsonb,jsonb,text) TO tailorpath_api;
 END IF;
END $$;

CREATE OR REPLACE FUNCTION public.cad_archive_project(p_actor uuid,p_org uuid,p_project uuid,p_key uuid,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; result jsonb; scope text:='cad.archive.'||COALESCE(p_org::text,'personal')||'.'||p_project;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 result:=public.commerce_begin_command(p_actor,scope,p_key,'{}');
 IF result IS NOT NULL THEN RETURN result; END IF;
 UPDATE public.cad_projects p SET deleted_at=now() WHERE p.id=p_project AND p.deleted_at IS NULL
  AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
   AND public.cad_project_source_access(p_actor,p.tailor_business_id,p.cad_garment_id);
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'cad.project.archived','cad_project',p_project,p_request_id);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',p_project));
END $$;

CREATE OR REPLACE FUNCTION public.cad_enqueue(p_actor uuid,p_org uuid,p_project uuid,p_revision uuid,p_key uuid,p_kind text,p_settings jsonb,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; job uuid; queue uuid; cached jsonb; source jsonb; command_scope text;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 IF p_kind NOT IN ('marker','export') THEN RAISE invalid_parameter_value; END IF;
 SELECT v.revision_content INTO source FROM public.cad_projects p JOIN public.cad_project_versions v ON v.cad_project_id=p.id
 WHERE p.id=p_project AND p.deleted_at IS NULL AND v.id=p_revision AND v.revision_content IS NOT NULL
  AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
   AND public.cad_project_source_access(p_actor,p.tailor_business_id,p.cad_garment_id) FOR SHARE OF p;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF source#>>'{document,geometryValid}' IS DISTINCT FROM 'true' THEN
  RAISE EXCEPTION 'Resolve blocking pattern issues first.' USING ERRCODE='22023';
 END IF;
 IF p_kind='export' AND p_settings->>'purpose' IS DISTINCT FROM 'evaluation' THEN RAISE insufficient_privilege; END IF;
 command_scope:='cad.'||p_kind||'.'||COALESCE(p_org::text,'personal')||'.'||p_project;
 cached:=public.commerce_begin_command(p_actor,command_scope,p_key,jsonb_build_object('revisionId',p_revision,'settings',p_settings));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 -- Serialize the per-user queue limit across projects and both job types.
 PERFORM 1 FROM public.profiles WHERE id=p_actor FOR UPDATE;
 IF (SELECT count(*) FROM public.cad_marker_jobs j JOIN public.background_jobs q ON q.id=j.queue_id
      WHERE j.requested_by=p_actor AND j.status IN ('queued','processing') AND q.status IN ('queued','retry','running')) +
    (SELECT count(*) FROM public.cad_exports j JOIN public.background_jobs q ON q.id=j.queue_id
      WHERE j.requested_by=p_actor AND j.job_settings IS NOT NULL AND j.status IN ('queued','processing') AND q.status IN ('queued','retry','running')) >= 6 THEN
  RAISE EXCEPTION 'Wait for a CAD job to finish or cancel one before adding another.' USING ERRCODE='TP409';
 END IF;
 job:=gen_random_uuid();
 INSERT INTO public.background_jobs(job_type,payload,max_attempts)
 VALUES('cad.'||p_kind,jsonb_build_object('id',job),3) RETURNING id INTO queue;
 IF p_kind='marker' THEN
  INSERT INTO public.cad_marker_jobs(id,revision_id,requested_by,settings,queue_id) VALUES(job,p_revision,p_actor,p_settings,queue);
 ELSE
  INSERT INTO public.cad_exports(id,cad_project_version_id,requested_by,export_format,job_settings,queue_id)
  VALUES(job,p_revision,p_actor,p_settings->>'format',p_settings,queue);
 END IF;
 PERFORM public.identity_audit(p_actor,'cad.'||p_kind||'.requested','cad_job',job,p_request_id);
 RETURN public.commerce_end_command(p_actor,command_scope,p_key,jsonb_build_object('id',job,'status','queued'));
END $$;

CREATE OR REPLACE FUNCTION public.cad_cancel_job(p_actor uuid,p_org uuid,p_job uuid,p_kind text,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; changed uuid;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 IF p_kind='marker' THEN
  UPDATE public.cad_marker_jobs j SET status='cancelled',completed_at=now()
  FROM public.cad_project_versions v JOIN public.cad_projects p ON p.id=v.cad_project_id
  WHERE j.id=p_job AND j.revision_id=v.id AND j.status IN ('queued','processing','cancelled') AND p.deleted_at IS NULL
   AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
   AND public.cad_project_source_access(p_actor,p.tailor_business_id,p.cad_garment_id)
  RETURNING j.id INTO changed;
 ELSE
  UPDATE public.cad_exports j SET status='cancelled',completed_at=now()
  FROM public.cad_project_versions v JOIN public.cad_projects p ON p.id=v.cad_project_id
  WHERE j.id=p_job AND j.cad_project_version_id=v.id AND j.job_settings IS NOT NULL AND j.status IN ('queued','processing','cancelled') AND p.deleted_at IS NULL
   AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
   AND public.cad_project_source_access(p_actor,p.tailor_business_id,p.cad_garment_id)
  RETURNING j.id INTO changed;
 END IF;
 IF changed IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'cad.'||p_kind||'.cancelled','cad_job',changed,p_request_id);
 RETURN jsonb_build_object('id',changed,'status','cancelled');
END $$;
