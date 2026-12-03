-- Existing video metadata stays intact. Legacy public URLs require re-ingestion before secure playback.
ALTER TABLE public.videos ADD COLUMN organization_id uuid REFERENCES public.organizations(id) ON DELETE RESTRICT,
 ADD COLUMN description text NOT NULL DEFAULT '', ADD COLUMN hashtags text[] NOT NULL DEFAULT '{}',
 ADD COLUMN audience text NOT NULL DEFAULT 'public' CHECK(audience IN ('public','followers','private')),
 ADD COLUMN rights_confirmed_at timestamptz,ADD COLUMN version integer NOT NULL DEFAULT 1,
 ADD COLUMN comments_enabled boolean NOT NULL DEFAULT true;
ALTER TABLE public.videos DROP CONSTRAINT videos_processing_status_check,DROP CONSTRAINT videos_moderation_status_check,
 DROP CONSTRAINT videos_language_check,DROP CONSTRAINT videos_category_check;
ALTER TABLE public.videos ADD CHECK(processing_status IN ('uploading','processing','ready','failed','awaiting_upload','uploaded','cancelled','quarantined','deleted')),
 ADD CHECK(moderation_status IN ('pending','published','flagged','removed','draft','submitted','under_review','changes_requested','rejected','scheduled','unpublished','restricted','archived')),
 ADD CHECK(language IN ('en','kn','te','hi','ta','ml','mr','bn')),
 ADD CHECK(category IN ('stitching_tutorial','cutting_tutorial','fashion_design','sewing_technique','machine_maintenance','vendor_showcase',
   'product_demo','embroidery','business_tips','cad_tutorial','boutique_portfolio','training'));
ALTER TABLE public.videos ALTER COLUMN processing_status SET DEFAULT 'awaiting_upload', ALTER COLUMN moderation_status SET DEFAULT 'draft';
ALTER TABLE public.video_media ADD COLUMN managed_provider text CHECK(managed_provider='cloudflare'),
 ADD COLUMN input_width int CHECK(input_width>0), ADD COLUMN input_height int CHECK(input_height>0),
 ADD COLUMN input_bytes bigint CHECK(input_bytes>0), ADD COLUMN provider_deleted_at timestamptz;
CREATE UNIQUE INDEX video_media_managed_provider_uid ON public.video_media(provider_asset_id) WHERE managed_provider IS NOT NULL;
CREATE INDEX video_creator_items ON public.videos(creator_id,created_at DESC,id DESC) WHERE deleted_at IS NULL;
CREATE INDEX video_published_items ON public.videos(published_at DESC,id DESC)
 WHERE moderation_status='published' AND processing_status='ready' AND deleted_at IS NULL;
CREATE INDEX video_published_category ON public.videos(category,published_at DESC,id DESC)
 WHERE moderation_status='published' AND processing_status='ready' AND deleted_at IS NULL;

CREATE TABLE public.video_upload_sessions (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), video_id uuid NOT NULL REFERENCES public.videos(id),
 creator_user_id uuid NOT NULL REFERENCES public.profiles(id), idempotency_key uuid NOT NULL,
 declared_bytes bigint NOT NULL CHECK(declared_bytes BETWEEN 1 AND 262144000), mime text NOT NULL CHECK(mime IN ('video/mp4','video/quicktime','video/webm')),
 content_fingerprint text NOT NULL CHECK(content_fingerprint ~ '^[a-f0-9]{64}$'),
 max_seconds int NOT NULL CHECK(max_seconds BETWEEN 15 AND 600),expires_at timestamptz NOT NULL,
 status text NOT NULL DEFAULT 'provisioning' CHECK(status IN ('provisioning','issued','processing','ready','failed','expired','cancelled')),
 provider_uid text UNIQUE,upload_url text,created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(creator_user_id,idempotency_key)
);
CREATE UNIQUE INDEX video_upload_one_active ON public.video_upload_sessions(video_id)
 WHERE status IN ('provisioning','issued','processing');
CREATE INDEX video_upload_owner_quota ON public.video_upload_sessions(creator_user_id,created_at);
CREATE TABLE public.video_state_history (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,video_id uuid NOT NULL REFERENCES public.videos(id),
 actor_id uuid REFERENCES public.profiles(id),domain text NOT NULL CHECK(domain IN ('media','publication')),
 previous_status text,next_status text NOT NULL, reason text,created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX video_history_lookup ON public.video_state_history(video_id,id DESC);
CREATE TRIGGER video_history_immutable BEFORE UPDATE OR DELETE ON public.video_state_history
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE TABLE public.video_provider_events (
 payload_sha256 text PRIMARY KEY CHECK(payload_sha256 ~ '^[a-f0-9]{64}$'),provider_uid text NOT NULL,
 received_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.video_creator_preferences (
 user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,preferred_languages text[] NOT NULL DEFAULT '{}',
 interests text[] NOT NULL DEFAULT '{}',personalization_enabled boolean NOT NULL DEFAULT true,
 followers_visible boolean NOT NULL DEFAULT true,follow_notifications boolean NOT NULL DEFAULT true
);
CREATE TABLE public.video_user_blocks (
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 blocked_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 created_at timestamptz NOT NULL DEFAULT now(),PRIMARY KEY(user_id,blocked_user_id),CHECK(user_id<>blocked_user_id)
);
CREATE TABLE public.video_creator_mutes (
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE CASCADE,PRIMARY KEY(user_id,creator_id)
);
CREATE TABLE public.video_hidden (
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
 PRIMARY KEY(user_id,video_id)
);
CREATE INDEX video_follow_by_follower ON public.creator_follows(follower_user_id,creator_id);
CREATE TABLE public.video_publishing_policy (
 publisher_type text PRIMARY KEY,enabled boolean NOT NULL
);
INSERT INTO public.video_publishing_policy VALUES
 ('creator',true),('trainer',true),('technician',false),('admin',true),
 ('vendor',false),('tailor_business',false),('boutique',false),('training_institute',false),('local_store',false),('creator_studio',false);

-- Public discovery and playback share the same visibility predicate. Signed-in owners and moderators use a separate preview check.
CREATE FUNCTION public.video_pair_blocked(a uuid,b uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT a IS NOT NULL AND b IS NOT NULL AND EXISTS(SELECT 1 FROM public.video_user_blocks
   WHERE (user_id=a AND blocked_user_id=b) OR (user_id=b AND blocked_user_id=a))
$$;
CREATE FUNCTION public.video_can_publish(p_actor uuid,p_org uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=p_actor AND p.account_status='active')
 AND CASE WHEN p_org IS NULL THEN EXISTS(
   SELECT 1 FROM public.user_roles u JOIN public.roles r ON r.id=u.role_id
   JOIN public.video_publishing_policy policy ON policy.publisher_type=CASE WHEN r.code='super_admin' THEN 'admin' ELSE r.code END AND policy.enabled
   WHERE u.user_id=p_actor AND u.organization_id IS NULL AND u.is_active AND u.grant_status='approved'
 ) ELSE EXISTS(
   SELECT 1 FROM public.organizations o JOIN public.video_publishing_policy policy ON policy.publisher_type=o.org_type AND policy.enabled
   WHERE o.id=p_org AND o.is_active AND o.verification_status='approved' AND public.identity_org_permission(p_actor,p_org,'organization.manage')
 ) END
$$;
CREATE FUNCTION public.video_visible(p_video uuid,p_viewer uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.videos v
  JOIN public.creator_profiles c ON c.id=v.creator_id AND c.is_active AND c.verification_status='approved'
  JOIN public.profiles p ON p.id=c.user_id AND p.account_status='active'
  JOIN public.video_media m ON m.video_id=v.id AND m.managed_provider='cloudflare' AND m.provider_deleted_at IS NULL
  WHERE v.id=p_video AND v.moderation_status='published' AND v.processing_status='ready' AND v.deleted_at IS NULL AND v.published_at<=now()
   AND public.video_can_publish(c.user_id,v.organization_id) AND NOT public.video_pair_blocked(p_viewer,c.user_id)
   AND (v.audience='public' OR (v.audience='followers' AND (c.user_id=p_viewer OR EXISTS(
       SELECT 1 FROM public.creator_follows f WHERE f.creator_id=c.id AND f.follower_user_id=p_viewer)))))
$$;

CREATE FUNCTION public.video_creator_save(p_actor uuid,p_org uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE c public.creator_profiles;
BEGIN
 IF NOT public.video_can_publish(p_actor,p_org) THEN RAISE insufficient_privilege; END IF;
 INSERT INTO public.creator_profiles(user_id,handle,display_name,bio,specialties,verification_status)
 VALUES(p_actor,p->>'handle',p->>'displayName',p->>'bio',ARRAY(SELECT jsonb_array_elements_text(p->'specialties')),'approved')
 ON CONFLICT(user_id) DO UPDATE SET handle=EXCLUDED.handle,display_name=EXCLUDED.display_name,bio=EXCLUDED.bio,specialties=EXCLUDED.specialties
 WHERE creator_profiles.is_active AND creator_profiles.verification_status NOT IN ('suspended','reverification_required')
 RETURNING * INTO c;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 IF c.verification_status<>'approved' THEN UPDATE public.creator_profiles SET verification_status='approved' WHERE id=c.id; END IF;
 PERFORM public.identity_audit(p_actor,'video.creator.saved','creator_profile',c.id,p_request);
 RETURN jsonb_build_object('id',c.id,'handle',c.handle);
END $$;

CREATE FUNCTION public.video_edit_draft(p_actor uuid,p_org uuid,p_id uuid,p_key uuid,p jsonb,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE c uuid; v public.videos; cached jsonb; scope text:='video.draft:'||COALESCE(p_org::text,'personal');
BEGIN
 IF NOT public.video_can_publish(p_actor,p_org) THEN RAISE insufficient_privilege; END IF;
 SELECT id INTO c FROM public.creator_profiles WHERE user_id=p_actor AND is_active AND verification_status='approved';
 IF NOT FOUND THEN RAISE EXCEPTION 'Create your public creator profile first.' USING ERRCODE='TP409'; END IF;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('id',p_id));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 IF p_id IS NULL THEN
   INSERT INTO public.videos(creator_id,organization_id,title,caption,description,category,language,hashtags,audience,
      rights_confirmed_at,comments_enabled)
   VALUES(c,p_org,p->>'title',p->>'caption',p->>'description',p->>'category',p->>'language',
       ARRAY(SELECT jsonb_array_elements_text(p->'hashtags')),p->>'audience',
       CASE WHEN (p->>'confirmRights')::boolean THEN now() END,(p->>'commentsEnabled')::boolean) RETURNING * INTO v;
   INSERT INTO public.video_state_history(video_id,actor_id,domain,next_status) VALUES(v.id,p_actor,'publication','draft');
 ELSE
   SELECT * INTO v FROM public.videos WHERE id=p_id AND creator_id=c AND organization_id IS NOT DISTINCT FROM p_org AND deleted_at IS NULL FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   IF v.version IS DISTINCT FROM (p->>'version')::int OR v.moderation_status NOT IN ('draft','changes_requested','unpublished','rejected') THEN
     RAISE EXCEPTION 'Refresh the editable draft before saving.' USING ERRCODE='TP409'; END IF;
   UPDATE public.videos SET version=version+1,title=p->>'title',caption=p->>'caption',description=p->>'description',
      category=p->>'category',language=p->>'language',hashtags=ARRAY(SELECT jsonb_array_elements_text(p->'hashtags')),
      audience=p->>'audience',comments_enabled=(p->>'commentsEnabled')::boolean,
      rights_confirmed_at=CASE WHEN (p->>'confirmRights')::boolean THEN COALESCE(rights_confirmed_at,now()) END
    WHERE id=p_id RETURNING * INTO v;
 END IF;
 PERFORM public.identity_audit(p_actor,'video.draft.saved','video',v.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',v.id,'version',v.version));
END $$;

CREATE FUNCTION public.video_begin_upload(p_actor uuid,p_org uuid,p_id uuid,p_key uuid,p_bytes bigint,p_mime text,p_fingerprint text,p_max int) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE v public.videos; upload public.video_upload_sessions;
BEGIN
 IF NOT public.video_can_publish(p_actor,p_org) THEN RAISE insufficient_privilege; END IF;
 PERFORM 1 FROM public.profiles WHERE id=p_actor AND account_status='active' FOR UPDATE;
 SELECT d.* INTO v FROM public.videos d JOIN public.creator_profiles c ON c.id=d.creator_id
 WHERE d.id=p_id AND c.user_id=p_actor AND c.is_active AND c.verification_status='approved'
  AND d.organization_id IS NOT DISTINCT FROM p_org AND d.deleted_at IS NULL FOR UPDATE OF d;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF v.moderation_status NOT IN ('draft','changes_requested','unpublished','rejected') THEN
   RAISE EXCEPTION 'This video is not editable.' USING ERRCODE='TP409'; END IF;
 SELECT * INTO upload FROM public.video_upload_sessions WHERE creator_user_id=p_actor AND idempotency_key=p_key;
 IF FOUND THEN
   IF (upload.video_id,upload.declared_bytes,upload.mime,upload.content_fingerprint) IS DISTINCT FROM (p_id,p_bytes,p_mime,p_fingerprint) THEN
     RAISE EXCEPTION 'The upload key belongs to a different video or file.' USING ERRCODE='TP410'; END IF;
   IF upload.expires_at<=clock_timestamp() OR upload.status IN ('failed','expired','cancelled') THEN
     RAISE EXCEPTION 'Start a new upload session for this file.' USING ERRCODE='TP409'; END IF;
   RETURN jsonb_build_object('id',upload.id,'status',upload.status,'url',CASE WHEN upload.status='issued' THEN upload.upload_url END,
      'expiresAt',upload.expires_at,'provision',false);
 END IF;
 IF v.processing_status IN ('ready','processing','uploaded') THEN
   RAISE EXCEPTION 'Create a new draft to replace previously processed media.' USING ERRCODE='TP409'; END IF;
 IF EXISTS(SELECT 1 FROM public.video_upload_sessions WHERE video_id=p_id AND status IN ('issued','provisioning','processing')) THEN
   RAISE EXCEPTION 'Resume the existing upload or cancel it before replacing the file.' USING ERRCODE='TP409'; END IF;
 IF (SELECT count(*) FROM public.video_upload_sessions WHERE creator_user_id=p_actor AND created_at>=now()-interval '1 day')>=12
   OR (SELECT count(*) FROM public.video_upload_sessions WHERE creator_user_id=p_actor AND status IN ('issued','provisioning','processing')
      AND expires_at>now())>=3 THEN RAISE EXCEPTION 'Your video upload limit has been reached.' USING ERRCODE='TP409'; END IF;
 INSERT INTO public.video_upload_sessions(video_id,creator_user_id,idempotency_key,declared_bytes,mime,content_fingerprint,max_seconds,expires_at)
 VALUES(p_id,p_actor,p_key,p_bytes,p_mime,p_fingerprint,p_max,now()+interval '1 hour') RETURNING * INTO upload;
 UPDATE public.videos SET processing_status='uploading' WHERE id=v.id;
 INSERT INTO public.video_state_history(video_id,actor_id,domain,previous_status,next_status)
 VALUES(v.id,p_actor,'media',v.processing_status,'uploading');
 INSERT INTO public.background_jobs(job_type,payload,run_after)
 VALUES('video.expire_upload',jsonb_build_object('uploadId',upload.id),upload.expires_at);
 RETURN jsonb_build_object('id',upload.id,'status',upload.status,'expiresAt',upload.expires_at,'provision',true);
END $$;

CREATE FUNCTION public.video_finish_provision(p_actor uuid,p_id uuid,p_uid text,p_url text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE upload public.video_upload_sessions;
BEGIN
 UPDATE public.video_upload_sessions SET provider_uid=p_uid,upload_url=p_url,status='issued',updated_at=now()
 WHERE id=p_id AND creator_user_id=p_actor AND status='provisioning' AND expires_at>clock_timestamp() RETURNING * INTO upload;
 IF NOT FOUND THEN RETURN NULL; END IF;
 INSERT INTO public.background_jobs(job_type,payload,run_after,max_attempts)
 VALUES('video.reconcile',jsonb_build_object('uid',p_uid),now()+interval '3 minutes',10),
   ('video.expire_upload',jsonb_build_object('uploadId',upload.id),upload.expires_at+interval '24 hours',8);
 RETURN jsonb_build_object('id',upload.id,'status',upload.status,'url',upload.upload_url,'expiresAt',upload.expires_at);
END $$;

CREATE FUNCTION public.video_upload_state(p_actor uuid,p_org uuid,p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object('id',s.id,'status',CASE WHEN s.expires_at<=now() AND s.status IN ('provisioning','issued') THEN 'expired' ELSE s.status END,
  'url',CASE WHEN s.status='issued' AND s.expires_at>now() THEN s.upload_url END,'expiresAt',s.expires_at,
  'bytes',s.declared_bytes,'fingerprint',s.content_fingerprint)
 FROM public.video_upload_sessions s JOIN public.videos v ON v.id=s.video_id AND v.deleted_at IS NULL
 WHERE s.video_id=p_id AND s.creator_user_id=p_actor AND v.organization_id IS NOT DISTINCT FROM p_org
 AND public.video_can_publish(p_actor,p_org) ORDER BY s.created_at DESC LIMIT 1
$$;

CREATE FUNCTION public.video_receive_event(p_hash text,p_uid text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 INSERT INTO public.video_provider_events(payload_sha256,provider_uid) VALUES(p_hash,p_uid) ON CONFLICT DO NOTHING;
 IF NOT FOUND THEN RETURN false; END IF;
 INSERT INTO public.background_jobs(job_type,payload) VALUES('video.reconcile',jsonb_build_object('uid',p_uid));
 RETURN true;
END $$;

CREATE FUNCTION public.video_reconcile_media(p_uid text,p jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE s public.video_upload_sessions; v public.videos; next_state text; width int; height int; seconds numeric; size_bytes bigint;
BEGIN
 SELECT * INTO s FROM public.video_upload_sessions WHERE provider_uid=p_uid;
 IF NOT FOUND THEN RETURN 'unlinked'; END IF;
 SELECT * INTO v FROM public.videos WHERE id=s.video_id FOR UPDATE;
 SELECT * INTO s FROM public.video_upload_sessions WHERE id=s.id FOR UPDATE;
 IF s.status IN ('ready','cancelled','failed','expired') OR v.deleted_at IS NOT NULL OR v.moderation_status='removed' THEN RETURN 'terminal'; END IF;
 IF p->>'state' IN ('pendingupload','queued','downloading','inprogress','processing') THEN
  -- A pending upload can still be resumed. Transcoding states revoke the upload credential.
  IF p->>'state' IN ('inprogress','processing','queued') AND s.status='issued' THEN
   UPDATE public.video_upload_sessions SET status='processing',upload_url=NULL,updated_at=now() WHERE id=s.id;
   UPDATE public.videos SET processing_status='processing' WHERE id=v.id;
   INSERT INTO public.video_state_history(video_id,domain,previous_status,next_status)
   VALUES(v.id,'media',v.processing_status,'processing');
  END IF;
  RETURN 'waiting';
 END IF;
 IF p->>'state'='missing' THEN
  IF s.expires_at>now() THEN RETURN 'waiting'; END IF;
  next_state:='failed';
 ELSIF p->>'state'='error' THEN next_state:='failed';
 ELSIF p->>'state'='ready' AND (p->>'ready')::boolean THEN
  width:=(p->>'width')::int; height:=(p->>'height')::int; seconds:=(p->>'seconds')::numeric; size_bytes:=(p->>'bytes')::bigint;
  next_state:=CASE WHEN (p->>'signedOnly')::boolean IS TRUE AND width BETWEEN 16 AND 8192 AND height BETWEEN 16 AND 8192
    AND seconds>0 AND seconds<=s.max_seconds AND size_bytes=s.declared_bytes THEN 'ready' ELSE 'quarantined' END;
 ELSE RETURN 'waiting';
 END IF;
 IF next_state='ready' THEN
  INSERT INTO public.video_media(video_id,source_storage_path,provider_asset_id,managed_provider,input_width,input_height,input_bytes,aspect_ratio)
   VALUES(v.id,'cloudflare:'||p_uid,p_uid,'cloudflare',width,height,size_bytes,LEAST(99.999,round(width::numeric/height,3)))
   ON CONFLICT(video_id) DO UPDATE SET source_storage_path=EXCLUDED.source_storage_path,provider_asset_id=EXCLUDED.provider_asset_id,
      managed_provider=EXCLUDED.managed_provider,input_width=EXCLUDED.input_width,input_height=EXCLUDED.input_height,
      input_bytes=EXCLUDED.input_bytes,aspect_ratio=EXCLUDED.aspect_ratio,playback_hls_url=NULL,playback_mp4_url=NULL,
      thumbnail_url=NULL,provider_deleted_at=NULL;
 ELSE
  INSERT INTO public.background_jobs(job_type,payload) VALUES('video.delete_media',jsonb_build_object('uid',p_uid));
 END IF;
 UPDATE public.video_upload_sessions SET status=CASE WHEN next_state='ready' THEN 'ready' ELSE 'failed' END,upload_url=NULL,updated_at=now() WHERE id=s.id;
 UPDATE public.videos SET processing_status=next_state,duration_seconds=CASE WHEN next_state='ready' THEN ceil(seconds)::int END WHERE id=v.id;
 INSERT INTO public.video_state_history(video_id,domain,previous_status,next_status)
 VALUES(v.id,'media',v.processing_status,next_state);
 INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
 VALUES(s.creator_user_id,'system',CASE WHEN next_state='ready' THEN 'Video processed' ELSE 'Video processing needs attention' END,
   'Open Creator Studio for details.','/creator/videos/'||v.id,jsonb_build_object('videoId',v.id));
 RETURN next_state;
END $$;

CREATE FUNCTION public.video_expire_upload(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE s public.video_upload_sessions;
BEGIN
 SELECT * INTO s FROM public.video_upload_sessions WHERE id=p_id;
 IF NOT FOUND THEN RETURN; END IF;
 PERFORM 1 FROM public.videos WHERE id=s.video_id FOR UPDATE;
 SELECT * INTO s FROM public.video_upload_sessions WHERE id=p_id FOR UPDATE;
 IF s.expires_at>clock_timestamp() OR s.status NOT IN ('issued','provisioning','processing')
  OR (s.status='processing' AND s.expires_at+interval '24 hours'>clock_timestamp()) THEN RETURN; END IF;
 UPDATE public.video_upload_sessions SET status='expired',upload_url=NULL,updated_at=now() WHERE id=s.id;
 UPDATE public.videos SET processing_status='failed' WHERE id=s.video_id
  AND processing_status IN ('uploading','processing') AND NOT EXISTS(SELECT 1 FROM public.video_upload_sessions WHERE video_id=s.video_id AND created_at>s.created_at);
 IF FOUND THEN
  INSERT INTO public.video_state_history(video_id,domain,previous_status,next_status,reason)
   VALUES(s.video_id,'media',CASE WHEN s.status='processing' THEN 'processing' ELSE 'uploading' END,'failed',
   CASE WHEN s.status='processing' THEN 'Provider processing timed out' ELSE 'Upload authorization expired' END);
 END IF;
 IF s.provider_uid IS NOT NULL THEN
  INSERT INTO public.background_jobs(job_type,payload) VALUES('video.delete_media',jsonb_build_object('uid',s.provider_uid));
 END IF;
END $$;

CREATE FUNCTION public.video_cancel_upload(p_actor uuid,p_org uuid,p_video uuid,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE s public.video_upload_sessions;
BEGIN
 IF NOT public.video_can_publish(p_actor,p_org) THEN RAISE insufficient_privilege; END IF;
 PERFORM 1 FROM public.videos v JOIN public.creator_profiles c ON c.id=v.creator_id
 WHERE v.id=p_video AND c.user_id=p_actor AND v.organization_id IS NOT DISTINCT FROM p_org
 AND v.moderation_status IN ('draft','changes_requested','unpublished','rejected') AND v.deleted_at IS NULL FOR UPDATE OF v;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO s FROM public.video_upload_sessions WHERE video_id=p_video AND creator_user_id=p_actor ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF s.status='cancelled' THEN RETURN jsonb_build_object('id',s.id,'status',s.status); END IF;
 IF s.status NOT IN ('provisioning','issued','processing') THEN RAISE EXCEPTION 'This upload cannot be cancelled.' USING ERRCODE='TP409'; END IF;
 UPDATE public.video_upload_sessions SET status='cancelled',upload_url=NULL,updated_at=now() WHERE id=s.id;
 UPDATE public.videos SET processing_status='cancelled' WHERE id=p_video;
 INSERT INTO public.video_state_history(video_id,actor_id,domain,previous_status,next_status)
 VALUES(p_video,p_actor,'media',s.status,'cancelled');
 IF s.provider_uid IS NOT NULL THEN
  INSERT INTO public.background_jobs(job_type,payload) VALUES('video.delete_media',jsonb_build_object('uid',s.provider_uid));
 END IF;
 PERFORM public.identity_audit(p_actor,'video.upload.cancelled','video',p_video,p_request);
 RETURN jsonb_build_object('id',s.id,'status','cancelled');
END $$;

CREATE FUNCTION public.video_publication_command(p_actor uuid,p_org uuid,p_id uuid,p_key uuid,p_action text,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE v public.videos; c public.creator_profiles; next_status text; scope text:='video.publication'; cached jsonb; asset record; moderator boolean;
BEGIN
 moderator:=p_action IN ('review','approve','reject','changes','restrict','remove');
 IF moderator AND NOT public.identity_has_permission(p_actor,'content.moderate') THEN RAISE insufficient_privilege; END IF;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_object('id',p_id,'action',p_action,'reason',p_reason));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 SELECT * INTO v FROM public.videos WHERE id=p_id AND deleted_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO c FROM public.creator_profiles WHERE id=v.creator_id;
 IF NOT moderator AND (c.user_id<>p_actor OR v.organization_id IS DISTINCT FROM p_org) THEN RETURN NULL; END IF;
 IF p_action='submit' AND (NOT public.video_can_publish(p_actor,p_org) OR c.verification_status<>'approved' OR NOT c.is_active)
 THEN RAISE insufficient_privilege; END IF;
 IF moderator AND p_action='approve' AND (c.user_id=p_actor OR NOT public.video_can_publish(c.user_id,v.organization_id)
       OR c.verification_status<>'approved' OR NOT c.is_active) THEN RAISE insufficient_privilege; END IF;
 next_status:=CASE
   WHEN p_action='submit' AND v.moderation_status IN ('draft','changes_requested','rejected','unpublished')
    AND v.processing_status='ready' AND v.rights_confirmed_at IS NOT NULL THEN 'submitted'
   WHEN p_action='review' AND v.moderation_status='submitted' THEN 'under_review'
   WHEN p_action='approve' AND v.moderation_status IN ('submitted','under_review') AND v.processing_status='ready'
     AND v.rights_confirmed_at IS NOT NULL THEN 'published'
   WHEN p_action='reject' AND v.moderation_status IN ('submitted','under_review') THEN 'rejected'
   WHEN p_action='changes' AND v.moderation_status IN ('submitted','under_review') THEN 'changes_requested'
   WHEN p_action='unpublish' AND v.moderation_status='published' THEN 'unpublished'
   WHEN p_action='restrict' AND v.moderation_status='published' THEN 'restricted'
   WHEN p_action IN ('remove','delete') AND v.moderation_status<>'removed' THEN 'removed' END;
 IF next_status IS NULL OR (p_action IN ('reject','changes','restrict','remove') AND NULLIF(btrim(p_reason),'') IS NULL) THEN
  RAISE EXCEPTION 'This publication transition is unavailable.' USING ERRCODE='TP409'; END IF;
 UPDATE public.videos SET moderation_status=next_status,
   published_at=CASE WHEN next_status='published' THEN now() ELSE published_at END,
   deleted_at=CASE WHEN next_status='removed' THEN now() ELSE deleted_at END,
   processing_status=CASE WHEN next_status='removed' THEN 'deleted' ELSE processing_status END,version=version+1 WHERE id=v.id;
 IF next_status='removed' THEN
   FOR asset IN SELECT provider_uid FROM public.video_upload_sessions WHERE video_id=v.id AND provider_uid IS NOT NULL LOOP
    INSERT INTO public.background_jobs(job_type,payload) VALUES('video.delete_media',jsonb_build_object('uid',asset.provider_uid));
   END LOOP;
   UPDATE public.video_upload_sessions SET status='cancelled',upload_url=NULL,updated_at=now() WHERE video_id=v.id AND status IN ('provisioning','issued','processing');
 END IF;
 INSERT INTO public.video_state_history(video_id,actor_id,domain,previous_status,next_status,reason)
 VALUES(v.id,p_actor,'publication',v.moderation_status,next_status,p_reason);
 IF moderator THEN
  INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
  VALUES(c.user_id,'system','Video review updated','Open Creator Studio to see the decision.','/creator/videos/'||v.id,jsonb_build_object('videoId',v.id));
 END IF;
 PERFORM public.identity_audit(p_actor,'video.publication.'||next_status,'video',v.id,p_request);
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',v.id,'status',next_status));
END $$;

CREATE FUNCTION public.video_mark_provider_deleted(p_uid text) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 UPDATE public.video_media SET provider_deleted_at=now() WHERE managed_provider='cloudflare' AND provider_asset_id=p_uid AND provider_deleted_at IS NULL
$$;

DO $migration$
DECLARE tab text;
BEGIN
 FOREACH tab IN ARRAY ARRAY['video_upload_sessions','video_state_history','video_provider_events','video_creator_preferences',
   'video_user_blocks','video_creator_mutes','video_hidden','video_publishing_policy'] LOOP
  EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',tab);
  EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated',tab);
 END LOOP;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  FOREACH tab IN ARRAY ARRAY['video_state_history','video_creator_preferences','video_user_blocks','video_creator_mutes','video_hidden',
      'video_publishing_policy','videos','video_media','creator_profiles','video_likes','video_saves','video_comments','creator_follows','tagged_products','content_reports'] LOOP
   EXECUTE format('CREATE POLICY video_api_read ON public.%I FOR SELECT TO tailorpath_api USING (true)',tab);
   EXECUTE format('GRANT SELECT ON public.%I TO tailorpath_api',tab);
  END LOOP;
 END IF;
 -- Retire raw public delivery for legacy bucket objects. The secure feed only serves managed media.
 IF to_regclass('storage.buckets') IS NOT NULL THEN
   UPDATE storage.buckets SET public=false WHERE id IN ('published-videos','video-thumbnails');
   IF to_regclass('storage.objects') IS NOT NULL AND EXISTS(SELECT 1 FROM pg_policy
    WHERE polrelid='storage.objects'::regclass AND polname='tp_public_buckets_read') THEN
    EXECUTE 'ALTER POLICY tp_public_buckets_read ON storage.objects USING (bucket_id IN (''public-product-media'',''public-store-media'',''public-profile-media''))';
   END IF;
 END IF;
END
$migration$;

REVOKE ALL ON public.creator_profiles,public.videos,public.video_media,public.video_likes,public.video_saves,public.video_comments,
 public.creator_follows,public.tagged_products,public.content_reports FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.video_pair_blocked(uuid,uuid),public.video_can_publish(uuid,uuid),public.video_visible(uuid,uuid),
 public.video_creator_save(uuid,uuid,jsonb,text),public.video_edit_draft(uuid,uuid,uuid,uuid,jsonb,text),
 public.video_begin_upload(uuid,uuid,uuid,uuid,bigint,text,text,int),public.video_finish_provision(uuid,uuid,text,text),
 public.video_upload_state(uuid,uuid,uuid),public.video_receive_event(text,text),public.video_reconcile_media(text,jsonb),
 public.video_expire_upload(uuid),public.video_cancel_upload(uuid,uuid,uuid,text),public.video_mark_provider_deleted(text),
 public.video_publication_command(uuid,uuid,uuid,uuid,text,text,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.video_pair_blocked(uuid,uuid),public.video_can_publish(uuid,uuid),public.video_visible(uuid,uuid),
    public.video_creator_save(uuid,uuid,jsonb,text),public.video_edit_draft(uuid,uuid,uuid,uuid,jsonb,text),
    public.video_begin_upload(uuid,uuid,uuid,uuid,bigint,text,text,int),public.video_finish_provision(uuid,uuid,text,text),
    public.video_upload_state(uuid,uuid,uuid),public.video_receive_event(text,text),public.video_cancel_upload(uuid,uuid,uuid,text),
    public.video_publication_command(uuid,uuid,uuid,uuid,text,text,text) TO tailorpath_api;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.video_reconcile_media(text,jsonb),public.video_expire_upload(uuid),
    public.video_mark_provider_deleted(text) TO tailorpath_worker;
 END IF;
END
$migration$;

CREATE FUNCTION public.video_admin_media_jobs(p_actor uuid,p_cursor uuid,p_limit int)
RETURNS TABLE(id uuid,type text,status text,attempts int,"maxAttempts" int,"runAfter" timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT j.id,j.job_type,j.status,j.attempts,j.max_attempts,j.run_after FROM public.background_jobs j
 WHERE public.identity_has_permission(p_actor,'content.moderate') AND j.job_type LIKE 'video.%'
  AND (p_cursor IS NULL OR j.id>p_cursor) ORDER BY j.id LIMIT least(p_limit,101)
$$;
REVOKE ALL ON FUNCTION public.video_admin_media_jobs(uuid,uuid,int) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.video_needs_reconcile(p_uid text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT EXISTS(SELECT 1 FROM public.video_upload_sessions WHERE provider_uid=p_uid AND status IN ('issued','processing'))
$$;
CREATE FUNCTION public.video_expiring_provider_uid(p_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT provider_uid FROM public.video_upload_sessions WHERE id=p_id AND expires_at<=now()
  AND (status='issued' OR (status='processing' AND expires_at+interval '24 hours'<=now()))
$$;
REVOKE ALL ON FUNCTION public.video_needs_reconcile(text),public.video_expiring_provider_uid(uuid) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN
  GRANT EXECUTE ON FUNCTION public.video_needs_reconcile(text),public.video_expiring_provider_uid(uuid) TO tailorpath_worker;
 END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.video_admin_media_jobs(uuid,uuid,int) TO tailorpath_api;
 END IF;
END
$migration$;
