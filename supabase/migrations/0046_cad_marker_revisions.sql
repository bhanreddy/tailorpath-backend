CREATE TABLE public.cad_marker_versions (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 job_id uuid NOT NULL REFERENCES public.cad_marker_jobs(id),
 parent_id uuid REFERENCES public.cad_marker_versions(id),
 version_number integer NOT NULL CHECK(version_number>0),
 layout jsonb NOT NULL CHECK(jsonb_typeof(layout)='object' AND octet_length(layout::text)<=524288
  AND layout->'valid' IS NOT DISTINCT FROM 'true'::jsonb AND layout->'issues' IS NOT DISTINCT FROM '[]'::jsonb
  AND layout->'unplaced' IS NOT DISTINCT FROM '[]'::jsonb),
 checksum text NOT NULL CHECK(checksum ~ '^[0-9a-f]{64}$'),
 authored_by uuid NOT NULL REFERENCES public.profiles(id),
 created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(job_id,version_number)
);
CREATE INDEX cad_marker_version_cursor ON public.cad_marker_versions(job_id,id);
CREATE INDEX cad_marker_job_cursor ON public.cad_marker_jobs(revision_id,id);
CREATE TRIGGER cad_marker_version_immutable BEFORE UPDATE OR DELETE ON public.cad_marker_versions
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

ALTER TABLE public.cad_marker_versions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.cad_marker_versions FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.cad_save_marker_version(p_actor uuid,p_org uuid,p_job uuid,p_parent uuid,p_key uuid,
 p_request_body jsonb,p_layout jsonb,p_request_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE business uuid; previous public.cad_marker_versions; cached jsonb; version_id uuid; checksum text; next_version int;
 command_scope text:='cad.marker.save.'||COALESCE(p_org::text,'personal')||'.'||p_job;
BEGIN
 business:=public.cad_workspace(p_actor,p_org,'cad.projects.write');
 PERFORM 1 FROM public.cad_marker_jobs j JOIN public.cad_project_versions v ON v.id=j.revision_id
 JOIN public.cad_projects p ON p.id=v.cad_project_id WHERE j.id=p_job AND p.deleted_at IS NULL
  AND ((business IS NULL AND p.tailor_business_id IS NULL AND p.owner_user_id=p_actor) OR p.tailor_business_id=business)
  AND public.cad_project_source_access(p_actor,p.tailor_business_id,p.cad_garment_id)
  AND j.status='completed' FOR UPDATE OF j FOR SHARE OF p;
 IF NOT FOUND THEN RETURN NULL; END IF;
 cached:=public.commerce_begin_command(p_actor,command_scope,p_key,p_request_body);
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT * INTO previous FROM public.cad_marker_versions WHERE job_id=p_job ORDER BY version_number DESC LIMIT 1;
 IF previous.id IS DISTINCT FROM p_parent THEN
  RAISE EXCEPTION 'The marker changed. Open its latest saved revision before editing.' USING ERRCODE='TP409';
 END IF;
 IF p_layout->'valid' IS DISTINCT FROM 'true'::jsonb
   OR p_layout->'issues' IS DISTINCT FROM '[]'::jsonb OR p_layout->'unplaced' IS DISTINCT FROM '[]'::jsonb THEN
  RAISE EXCEPTION 'Resolve marker validation issues before saving.' USING ERRCODE='22023';
 END IF;
 next_version:=COALESCE(previous.version_number,0)+1;
 checksum:=encode(sha256(convert_to(p_layout::text,'UTF8')),'hex');
 INSERT INTO public.cad_marker_versions(job_id,parent_id,version_number,layout,checksum,authored_by)
 VALUES(p_job,p_parent,next_version,p_layout,checksum,p_actor) RETURNING id INTO version_id;
 PERFORM public.identity_audit(p_actor,'cad.marker.versioned','cad_marker_version',version_id,p_request_id);
 RETURN public.commerce_end_command(p_actor,command_scope,p_key,jsonb_build_object('id',version_id,'version',next_version,'checksum',checksum));
END $$;

REVOKE ALL ON FUNCTION public.cad_save_marker_version(uuid,uuid,uuid,uuid,uuid,jsonb,jsonb,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT SELECT ON public.cad_marker_versions TO tailorpath_api;
  CREATE POLICY cad_marker_versions_api ON public.cad_marker_versions FOR SELECT TO tailorpath_api USING (true);
  GRANT EXECUTE ON FUNCTION public.cad_save_marker_version(uuid,uuid,uuid,uuid,uuid,jsonb,jsonb,text) TO tailorpath_api;
 END IF;
END $$;

-- Allow configured large-format PDF sheets in the existing CAD export queue.
ALTER TABLE public.cad_exports DROP CONSTRAINT cad_exports_export_format_check;
ALTER TABLE public.cad_exports ADD CHECK (
 export_format IN ('pdf_a4_tiled','pdf_a3_tiled','pdf_full_scale','pdf_plotter','svg','dxf')
);
