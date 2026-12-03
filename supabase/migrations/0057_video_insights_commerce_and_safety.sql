CREATE TABLE public.video_watch_sessions (
 id uuid PRIMARY KEY,user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 video_id uuid NOT NULL REFERENCES public.videos(id),watched_seconds int NOT NULL DEFAULT 0 CHECK(watched_seconds>=0),
 started_at timestamptz NOT NULL DEFAULT clock_timestamp(),updated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX video_watch_insights ON public.video_watch_sessions(video_id,started_at);
CREATE INDEX video_watch_actor_window ON public.video_watch_sessions(user_id,started_at);

CREATE FUNCTION public.video_watch_progress(p_actor uuid,p_id uuid,p_session uuid,p_seconds int) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE counted int; duration int;
BEGIN
 IF NOT public.video_visible(p_id,p_actor) THEN RETURN NULL; END IF;
 SELECT duration_seconds INTO duration FROM public.videos WHERE id=p_id;
 IF p_seconds=0 THEN
  PERFORM 1 FROM public.profiles WHERE id=p_actor FOR UPDATE;
  IF (SELECT count(*) FROM public.video_watch_sessions WHERE user_id=p_actor AND started_at>now()-interval '1 hour')>=120
   AND NOT EXISTS(SELECT 1 FROM public.video_watch_sessions WHERE id=p_session AND user_id=p_actor) THEN
   RAISE EXCEPTION 'Viewing history limit reached.' USING ERRCODE='TP409';
  END IF;
  INSERT INTO public.video_watch_sessions(id,user_id,video_id) VALUES(p_session,p_actor,p_id) ON CONFLICT DO NOTHING;
 END IF;
 UPDATE public.video_watch_sessions
  SET watched_seconds=greatest(watched_seconds,least(p_seconds,duration,
       floor(extract(epoch FROM clock_timestamp()-started_at))::int)),updated_at=clock_timestamp()
  WHERE id=p_session AND user_id=p_actor AND video_id=p_id AND started_at>now()-interval '30 minutes'
  RETURNING watched_seconds INTO counted;
 IF NOT FOUND THEN RETURN NULL; END IF;
 RETURN jsonb_build_object('seconds',counted);
END $$;

CREATE FUNCTION public.video_change_tag(p_actor uuid,p_org uuid,p_video uuid,p_product uuid,p_enabled boolean,p_second int,p_trace text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE v public.videos;
BEGIN
 IF NOT public.video_can_publish(p_actor,p_org) THEN RAISE insufficient_privilege; END IF;
 SELECT d.* INTO v FROM public.videos d JOIN public.creator_profiles c ON c.id=d.creator_id
 WHERE c.user_id=p_actor AND d.organization_id IS NOT DISTINCT FROM p_org AND d.id=p_video AND d.deleted_at IS NULL FOR UPDATE OF d;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF v.moderation_status NOT IN ('draft','changes_requested','unpublished','rejected')
   OR (p_second IS NOT NULL AND (v.duration_seconds IS NULL OR p_second>=v.duration_seconds)) THEN
  RAISE EXCEPTION 'Change product tags on an editable video with a valid timestamp.' USING ERRCODE='TP409';
 END IF;
 IF p_enabled THEN
  IF NOT EXISTS(SELECT 1 FROM public.market_products WHERE id=p_product) THEN RETURN NULL; END IF;
  IF (SELECT count(*) FROM public.tagged_products WHERE video_id=p_video)>=5
    AND NOT EXISTS(SELECT 1 FROM public.tagged_products WHERE video_id=p_video AND product_id=p_product) THEN
   RAISE EXCEPTION 'A video may tag up to five products.' USING ERRCODE='TP409';
  END IF;
  INSERT INTO public.tagged_products(video_id,product_id,timestamp_seconds) VALUES(p_video,p_product,p_second)
   ON CONFLICT(video_id,product_id) DO UPDATE SET timestamp_seconds=excluded.timestamp_seconds;
 ELSE DELETE FROM public.tagged_products WHERE video_id=p_video AND product_id=p_product; END IF;
 PERFORM public.identity_audit(p_actor,'video.product_tag.changed','video',p_video,p_trace);
 RETURN jsonb_build_object('id',p_product,'enabled',p_enabled);
END $$;

CREATE TABLE public.video_product_clicks (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),buyer_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 video_id uuid NOT NULL REFERENCES public.videos(id),product_id uuid NOT NULL REFERENCES public.products(id),
 clicked_at timestamptz NOT NULL DEFAULT now(),click_hour timestamptz NOT NULL DEFAULT date_trunc('hour',now()),
 UNIQUE(buyer_id,video_id,product_id,click_hour)
);
CREATE INDEX video_click_attribution ON public.video_product_clicks(buyer_id,product_id,clicked_at DESC,id DESC);
CREATE INDEX video_click_insights ON public.video_product_clicks(video_id,clicked_at);
CREATE TABLE public.video_order_attribution (
 order_item_id uuid PRIMARY KEY REFERENCES public.order_items(id) ON DELETE RESTRICT,
 click_id uuid NOT NULL REFERENCES public.video_product_clicks(id),creator_id uuid NOT NULL REFERENCES public.creator_profiles(id),
 video_id uuid NOT NULL REFERENCES public.videos(id),recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX video_attribution_insights ON public.video_order_attribution(video_id,recorded_at);
CREATE TRIGGER video_order_attribution_immutable BEFORE UPDATE OR DELETE ON public.video_order_attribution
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE FUNCTION public.video_product_click(p_actor uuid,p_video uuid,p_product uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT public.video_visible(p_video,p_actor) OR NOT EXISTS(
   SELECT 1 FROM public.tagged_products t JOIN public.market_products m ON m.id=t.product_id
   WHERE t.video_id=p_video AND t.product_id=p_product) THEN RETURN NULL; END IF;
 INSERT INTO public.video_product_clicks(buyer_id,video_id,product_id) VALUES(p_actor,p_video,p_product)
 ON CONFLICT(buyer_id,video_id,product_id,click_hour) DO NOTHING;
 RETURN jsonb_build_object('id',p_product);
END $$;
CREATE FUNCTION public.video_attribute_order() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.offer_id IS NULL THEN RETURN NULL; END IF;
 INSERT INTO public.video_order_attribution(order_item_id,click_id,creator_id,video_id)
 SELECT NEW.id,k.id,v.creator_id,k.video_id FROM public.orders o
 JOIN public.product_variants variant ON variant.id=NEW.variant_id
 JOIN public.video_product_clicks k ON k.buyer_id=o.user_id AND k.product_id=variant.product_id
 JOIN public.videos v ON v.id=k.video_id JOIN public.creator_profiles c ON c.id=v.creator_id
 WHERE o.id=NEW.order_id AND o.checkout_session_id IS NOT NULL AND c.user_id<>o.user_id
   AND k.clicked_at BETWEEN now()-interval '7 days' AND now() AND public.video_visible(v.id,o.user_id)
   AND EXISTS(SELECT 1 FROM public.tagged_products t WHERE t.video_id=v.id AND t.product_id=variant.product_id)
 ORDER BY k.clicked_at DESC,k.id DESC LIMIT 1 ON CONFLICT(order_item_id) DO NOTHING;
 RETURN NULL;
END $$;
CREATE TRIGGER video_attribute_order AFTER INSERT ON public.order_items
 FOR EACH ROW EXECUTE FUNCTION public.video_attribute_order();

ALTER TABLE public.content_reports ADD COLUMN decision_note text,ADD COLUMN reviewed_at timestamptz;
CREATE FUNCTION public.video_report(p_actor uuid,p_type text,p_target uuid,p_reason text,p_details text,p_key uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE saved uuid; cached jsonb; scope text:='video.report';
BEGIN
 IF p_type='video' THEN
   IF NOT public.video_visible(p_target,p_actor) THEN RETURN NULL; END IF;
 ELSIF p_type='comment' THEN
   IF NOT EXISTS(SELECT 1 FROM public.video_comments c WHERE c.id=p_target AND c.moderation_status='published'
     AND NOT public.video_pair_blocked(p_actor,c.user_id) AND public.video_visible(c.video_id,p_actor)) THEN RETURN NULL; END IF;
 ELSE RAISE invalid_parameter_value;
 END IF;
 cached:=public.commerce_begin_command(p_actor,scope,p_key,jsonb_build_array(p_type,p_target,p_reason,p_details));
 IF cached IS NOT NULL THEN RETURN cached; END IF;
 PERFORM 1 FROM public.profiles WHERE id=p_actor FOR UPDATE;
 SELECT id INTO saved FROM public.content_reports WHERE reporter_user_id=p_actor AND target_type=p_type
  AND target_id=p_target AND status IN ('open','under_review') ORDER BY created_at LIMIT 1;
 IF NOT FOUND THEN
  INSERT INTO public.content_reports(reporter_user_id,target_type,target_id,reason_code,details)
   VALUES(p_actor,p_type,p_target,p_reason,p_details) RETURNING id INTO saved;
 END IF;
 RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',saved));
END $$;
CREATE FUNCTION public.video_review_report(p_actor uuid,p_id uuid,p_status text,p_note text,p_trace text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE r public.content_reports; video uuid;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'content.moderate') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO r FROM public.content_reports WHERE id=p_id AND target_type IN ('video','comment') FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF r.status NOT IN ('open','under_review') THEN RAISE EXCEPTION 'This report is closed.' USING ERRCODE='TP409'; END IF;
 IF p_status='action_taken' THEN
  IF r.target_type='comment' THEN
   SELECT video_id INTO video FROM public.video_comments WHERE id=r.target_id;
   PERFORM 1 FROM public.videos WHERE id=video FOR UPDATE;
   UPDATE public.video_comments SET moderation_status='hidden',pinned=false,updated_at=now()
    WHERE id=r.target_id AND moderation_status='published';
  ELSIF EXISTS(SELECT 1 FROM public.videos WHERE id=r.target_id AND moderation_status='published') THEN
   RAISE EXCEPTION 'Restrict or remove the video before closing this report as action taken.' USING ERRCODE='TP409';
  END IF;
 END IF;
 UPDATE public.content_reports SET status=p_status,decision_note=p_note,reviewed_at=now(),reviewed_by=p_actor WHERE id=p_id;
 PERFORM public.identity_audit(p_actor,'video.report.'||p_status,'content_report',p_id,p_trace);
 RETURN jsonb_build_object('id',p_id,'status',p_status);
END $$;

CREATE FUNCTION public.video_set_publisher_policy(p_actor uuid,p_type text,p_enabled boolean,p_trace text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT public.identity_has_permission(p_actor,'platform.admin') AND NOT EXISTS(
   SELECT 1 FROM public.user_roles u JOIN public.roles r ON r.id=u.role_id
   JOIN public.profiles p ON p.id=u.user_id AND p.account_status='active'
   WHERE u.user_id=p_actor AND r.code='super_admin' AND u.organization_id IS NULL AND u.is_active AND u.grant_status='approved'
 ) THEN RAISE insufficient_privilege; END IF;
 UPDATE public.video_publishing_policy SET enabled=p_enabled WHERE publisher_type=p_type;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'video.publisher_policy.updated','publisher_policy',NULL,p_trace);
 RETURN jsonb_build_object('publisherType',p_type,'enabled',p_enabled);
END $$;

DO $migration$
DECLARE tab text;
BEGIN
 FOREACH tab IN ARRAY ARRAY['video_watch_sessions','video_product_clicks','video_order_attribution'] LOOP
  EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',tab);
  EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated',tab);
  IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
   EXECUTE format('GRANT SELECT ON public.%I TO tailorpath_api',tab);
   EXECUTE format('CREATE POLICY video_api_read ON public.%I FOR SELECT TO tailorpath_api USING (true)',tab);
  END IF;
 END LOOP;
END
$migration$;
REVOKE ALL ON FUNCTION public.video_watch_progress(uuid,uuid,uuid,int),public.video_change_tag(uuid,uuid,uuid,uuid,boolean,int,text),
 public.video_product_click(uuid,uuid,uuid),public.video_attribute_order(),public.video_report(uuid,text,uuid,text,text,uuid),
 public.video_review_report(uuid,uuid,text,text,text),public.video_set_publisher_policy(uuid,text,boolean,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.video_watch_progress(uuid,uuid,uuid,int),public.video_change_tag(uuid,uuid,uuid,uuid,boolean,int,text),
   public.video_product_click(uuid,uuid,uuid),public.video_report(uuid,text,uuid,text,text,uuid),public.video_review_report(uuid,uuid,text,text,text),
   public.video_set_publisher_policy(uuid,text,boolean,text) TO tailorpath_api;
 END IF;
END
$migration$;

-- References project public catalog metadata only and are checked again on every read.
CREATE VIEW public.video_reference_targets AS
 SELECT id,'store'::text AS kind,name AS title,NULL::text AS review FROM public.market_stores
 UNION ALL SELECT id,'tailor',name,NULL::text FROM public.market_tailors
 UNION ALL SELECT s.id,'service',s.name,NULL::text FROM public.services s
  JOIN public.service_categories c ON c.id=s.category_id WHERE s.is_active AND c.is_active
 UNION ALL SELECT id,'cad',definition->>'name',verification_status FROM public.pattern_template_versions
  WHERE review_state='published' AND definition IS NOT NULL;
CREATE TABLE public.video_references (
 video_id uuid NOT NULL REFERENCES public.videos(id),kind text NOT NULL CHECK(kind IN ('store','tailor','service','cad')),
 target_id uuid NOT NULL,PRIMARY KEY(video_id,kind,target_id)
);
ALTER TABLE public.video_references ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.video_references,public.video_reference_targets FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.video_change_reference(p_actor uuid,p_org uuid,p_video uuid,p_kind text,p_target uuid,p_enabled boolean,p_trace text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE v public.videos;
BEGIN
 IF NOT public.video_can_publish(p_actor,p_org) THEN RAISE insufficient_privilege; END IF;
 SELECT d.* INTO v FROM public.videos d JOIN public.creator_profiles c ON c.id=d.creator_id
  WHERE d.id=p_video AND c.user_id=p_actor AND d.organization_id IS NOT DISTINCT FROM p_org AND d.deleted_at IS NULL FOR UPDATE OF d;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF v.moderation_status NOT IN ('draft','changes_requested','unpublished','rejected') THEN
   RAISE EXCEPTION 'Edit references on a video draft.' USING ERRCODE='TP409';
 END IF;
 IF p_enabled THEN
  IF NOT EXISTS(SELECT 1 FROM public.video_reference_targets WHERE id=p_target AND kind=p_kind) THEN RETURN NULL; END IF;
  INSERT INTO public.video_references VALUES(p_video,p_kind,p_target) ON CONFLICT DO NOTHING;
  IF (SELECT count(*) FROM public.video_references WHERE video_id=p_video)>5 THEN
   RAISE EXCEPTION 'A video may link up to five business or CAD references.' USING ERRCODE='TP409';
  END IF;
 ELSE DELETE FROM public.video_references WHERE video_id=p_video AND kind=p_kind AND target_id=p_target; END IF;
 PERFORM public.identity_audit(p_actor,'video.reference.changed','video',p_video,p_trace);
 RETURN jsonb_build_object('id',p_target,'enabled',p_enabled);
END $$;
REVOKE ALL ON FUNCTION public.video_change_reference(uuid,uuid,uuid,text,uuid,boolean,text) FROM PUBLIC,anon,authenticated;

ALTER TABLE public.video_order_attribution ADD COLUMN rule_version smallint NOT NULL DEFAULT 1 CHECK(rule_version=1),
 ADD COLUMN attribution_window_days smallint NOT NULL DEFAULT 7 CHECK(attribution_window_days=7);
-- Read current values from the commerce source of truth. Unallocated order refunds conservatively withhold value.
CREATE VIEW public.video_attribution_line_status AS
 SELECT a.order_item_id,a.video_id,a.rule_version,a.recorded_at,
  CASE WHEN o.status='cancelled' OR child.status<>'delivered' OR payment.id IS NULL THEN 0
   WHEN payment.status='refunded' OR sums.unallocated>0 THEN 0
   ELSE greatest(line.line_total_minor-sums.line_refund,0) END AS remaining_order_value_minor,
  least(line.line_total_minor,sums.line_refund) AS processed_line_refund_minor,
  sums.unallocated>0 AS has_unallocated_refund
 FROM public.video_order_attribution a JOIN public.order_items line ON line.id=a.order_item_id
 JOIN public.orders o ON o.id=line.order_id JOIN public.vendor_orders child ON child.id=line.vendor_order_id
 LEFT JOIN LATERAL (SELECT p.id,p.status FROM public.payments p WHERE p.source_domain='product_order' AND p.source_id=o.id
  AND p.status IN ('captured','reconciled','refunded','partially_refunded') ORDER BY p.id LIMIT 1) payment ON true
 CROSS JOIN LATERAL (SELECT COALESCE(sum(r.amount_minor) FILTER (WHERE r.order_item_id=line.id),0) AS line_refund,
  COALESCE(sum(r.amount_minor) FILTER (WHERE r.order_item_id IS NULL),0) AS unallocated
  FROM public.refunds r WHERE r.payment_id=payment.id AND r.status='processed') sums;
REVOKE ALL ON public.video_attribution_line_status FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  CREATE POLICY video_references_api ON public.video_references FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.video_references,public.video_reference_targets,public.video_attribution_line_status TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.video_change_reference(uuid,uuid,uuid,text,uuid,boolean,text) TO tailorpath_api;
 END IF;
END
$migration$;

INSERT INTO public.role_permissions(role_id,permission_id)
 SELECT r.id,p.id FROM public.roles r CROSS JOIN public.permissions p
 WHERE r.code='content_moderator' AND p.code='admin.access' ON CONFLICT DO NOTHING;

CREATE FUNCTION public.video_clear_history(p_actor uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 DELETE FROM public.video_watch_sessions WHERE user_id=p_actor;
 RETURN jsonb_build_object('cleared',true);
END $$;
REVOKE ALL ON FUNCTION public.video_clear_history(uuid) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.video_clear_history(uuid) TO tailorpath_api;
 END IF;
END
$migration$;

CREATE FUNCTION public.video_retry_media_job(p_actor uuid,p_job uuid,p_trace text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT public.identity_has_permission(p_actor,'content.moderate') THEN RAISE insufficient_privilege; END IF;
 UPDATE public.background_jobs SET status='queued',attempts=0,run_after=now(),locked_at=NULL,locked_by=NULL,
   completed_at=NULL,last_error=NULL,updated_at=now()
 WHERE id=p_job AND status='dead_letter' AND job_type IN ('video.reconcile','video.expire_upload','video.delete_media');
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'video.media_job.retried','background_job',p_job,p_trace);
 RETURN jsonb_build_object('id',p_job,'status','queued');
END $$;
REVOKE ALL ON FUNCTION public.video_retry_media_job(uuid,uuid,text) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT EXECUTE ON FUNCTION public.video_retry_media_job(uuid,uuid,text) TO tailorpath_api;
 END IF;
END
$migration$;
