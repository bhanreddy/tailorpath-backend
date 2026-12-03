ALTER TABLE public.cad_exports
 DROP CONSTRAINT cad_exports_export_format_check,
 DROP CONSTRAINT cad_exports_status_check,
 ADD CHECK(export_format IN ('pdf_a4_tiled','pdf_a3_tiled','pdf_full_scale','svg','dxf')),
 ADD CHECK(status IN ('queued','processing','completed','failed','cancelled')),
 ADD COLUMN job_settings jsonb,
 ADD COLUMN queue_id uuid REFERENCES public.background_jobs(id),
 ADD COLUMN artifact_metadata jsonb;

CREATE TABLE public.cad_marker_jobs (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 revision_id uuid NOT NULL REFERENCES public.cad_project_versions(id),
 requested_by uuid NOT NULL REFERENCES public.profiles(id),
 settings jsonb NOT NULL,
 status text NOT NULL DEFAULT 'queued' CHECK(status IN ('queued','processing','completed','failed','cancelled')),
 queue_id uuid REFERENCES public.background_jobs(id),
 layout jsonb,
 created_at timestamptz NOT NULL DEFAULT now(),
 completed_at timestamptz
);
ALTER TABLE public.cad_marker_jobs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.cad_marker_jobs FROM PUBLIC,anon,authenticated;
CREATE INDEX cad_exports_by_revision ON public.cad_exports(cad_project_version_id,id) WHERE job_settings IS NOT NULL;
CREATE INDEX cad_pending_markers ON public.cad_marker_jobs(requested_by,status) WHERE status IN ('queued','processing');
CREATE INDEX cad_pending_exports ON public.cad_exports(requested_by,status) WHERE job_settings IS NOT NULL AND status IN ('queued','processing');

CREATE FUNCTION public.cad_enqueue(p_actor uuid,p_org uuid,p_project uuid,p_revision uuid,p_key uuid,p_kind text,p_settings jsonb,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; job uuid; queue uuid; cached jsonb; source jsonb; command_scope text;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 IF p_kind NOT IN ('marker','export') THEN RAISE invalid_parameter_value; END IF;
 SELECT v.revision_content INTO source FROM public.cad_projects p JOIN public.cad_project_versions v ON v.cad_project_id=p.id
 WHERE p.id=p_project AND p.deleted_at IS NULL AND v.id=p_revision AND v.revision_content IS NOT NULL
  AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business) FOR SHARE OF p;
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

CREATE FUNCTION public.cad_cancel_job(p_actor uuid,p_org uuid,p_job uuid,p_kind text,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; changed uuid;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 IF p_kind='marker' THEN
  UPDATE public.cad_marker_jobs j SET status='cancelled',completed_at=now()
  FROM public.cad_project_versions v JOIN public.cad_projects p ON p.id=v.cad_project_id
  WHERE j.id=p_job AND j.revision_id=v.id AND j.status IN ('queued','processing','cancelled') AND p.deleted_at IS NULL
   AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
  RETURNING j.id INTO changed;
 ELSE
  UPDATE public.cad_exports j SET status='cancelled',completed_at=now()
  FROM public.cad_project_versions v JOIN public.cad_projects p ON p.id=v.cad_project_id
  WHERE j.id=p_job AND j.cad_project_version_id=v.id AND j.job_settings IS NOT NULL AND j.status IN ('queued','processing','cancelled') AND p.deleted_at IS NULL
   AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
  RETURNING j.id INTO changed;
 END IF;
 IF changed IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'cad.'||p_kind||'.cancelled','cad_job',changed,p_request_id);
 RETURN jsonb_build_object('id',changed,'status','cancelled');
END $$;

CREATE FUNCTION public.cad_job_failed(p_queue uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.background_jobs WHERE id=p_queue AND job_type IN ('cad.marker','cad.export') AND status='dead_letter')
$$;
REVOKE ALL ON FUNCTION public.cad_job_failed(uuid) FROM PUBLIC,anon,authenticated;

REVOKE ALL ON FUNCTION public.cad_enqueue(uuid,uuid,uuid,uuid,uuid,text,jsonb,text),public.cad_cancel_job(uuid,uuid,uuid,text,text)
 FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.cad_marker_jobs,public.cad_exports TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.cad_job_failed(uuid),public.cad_enqueue(uuid,uuid,uuid,uuid,uuid,text,jsonb,text),
   public.cad_cancel_job(uuid,uuid,uuid,text,text) TO tailorpath_api;
  CREATE POLICY cad_marker_jobs_api ON public.cad_marker_jobs FOR ALL TO tailorpath_api USING (true) WITH CHECK (true);
  CREATE POLICY cad_exports_api ON public.cad_exports FOR ALL TO tailorpath_api USING (true) WITH CHECK (true);
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT SELECT(id,deleted_at) ON public.cad_projects TO tailorpath_worker;
  GRANT SELECT(id,cad_project_id,revision_content,content_checksum,created_at) ON public.cad_project_versions TO tailorpath_worker;
  GRANT SELECT,UPDATE ON public.cad_marker_jobs,public.cad_exports TO tailorpath_worker;
  CREATE POLICY cad_projects_worker ON public.cad_projects FOR SELECT TO tailorpath_worker USING (true);
  CREATE POLICY cad_revisions_worker ON public.cad_project_versions FOR SELECT TO tailorpath_worker USING (true);
  CREATE POLICY cad_marker_jobs_worker ON public.cad_marker_jobs FOR ALL TO tailorpath_worker USING (true) WITH CHECK (true);
  CREATE POLICY cad_exports_worker ON public.cad_exports FOR ALL TO tailorpath_worker USING (true) WITH CHECK (true);
 END IF;
END $$;
