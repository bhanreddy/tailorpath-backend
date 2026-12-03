CREATE FUNCTION public.studio_design_reference(p_actor uuid,p_org uuid,p_design uuid,p_media uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE b uuid; d public.studio_designs; path text;
BEGIN
 b:=public.studio_business(p_actor,p_org,'studio.designs');
 SELECT * INTO d FROM public.studio_designs WHERE id=p_design AND business_id=b AND archived_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF d.reference_path IS NOT NULL THEN RAISE EXCEPTION 'Create a new design version to add a different reference.' USING ERRCODE='TP409'; END IF;
 path:='studio-design/'||b::text||'/'||p_design::text||'/'||p_media::text;
 UPDATE public.studio_designs SET reference_path=path WHERE id=p_design;
 PERFORM public.identity_audit(p_actor,'studio.design.reference_added','studio_design',p_design,p_request);
 RETURN jsonb_build_object('id',p_design,'hasReference',true);
END $$;
REVOKE ALL ON FUNCTION public.studio_design_reference(uuid,uuid,uuid,uuid,text) FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.studio_design_reference(uuid,uuid,uuid,uuid,text) TO tailorpath_api;
 END IF;
END $$;
