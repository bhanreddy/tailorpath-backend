ALTER TABLE public.videos ADD COLUMN search_document tsvector GENERATED ALWAYS AS
 (to_tsvector('simple',coalesce(title,'')||' '||coalesce(caption,'')||' '||description)) STORED;
CREATE INDEX video_search_document ON public.videos USING gin(search_document) WHERE deleted_at IS NULL AND moderation_status='published';
CREATE INDEX video_search_hashtags ON public.videos USING gin(hashtags) WHERE deleted_at IS NULL AND moderation_status='published';
ALTER TABLE public.video_comments ADD COLUMN updated_at timestamptz NOT NULL DEFAULT now(),ADD COLUMN pinned boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX video_one_pinned_comment ON public.video_comments(video_id) WHERE pinned AND moderation_status='published';
CREATE INDEX video_comment_cursor ON public.video_comments(video_id,parent_comment_id,created_at,id) WHERE moderation_status='published';
CREATE INDEX video_report_owner_target ON public.content_reports(reporter_user_id,target_type,target_id,status);
CREATE TABLE public.video_comment_likes (
 comment_id uuid NOT NULL REFERENCES public.video_comments(id) ON DELETE CASCADE,
 user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,PRIMARY KEY(comment_id,user_id)
);
ALTER TABLE public.video_comment_likes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.video_comment_likes FROM PUBLIC,anon,authenticated;

UPDATE public.videos v SET like_count=(SELECT count(*) FROM public.video_likes k WHERE k.video_id=v.id),
 save_count=(SELECT count(*) FROM public.video_saves s WHERE s.video_id=v.id),
 comment_count=(SELECT count(*) FROM public.video_comments c WHERE c.video_id=v.id AND c.moderation_status='published');
UPDATE public.creator_profiles c SET follower_count=(SELECT count(*) FROM public.creator_follows f WHERE f.creator_id=c.id);
CREATE FUNCTION public.video_engagement_counts() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE delta int:=CASE WHEN TG_OP='DELETE' THEN -1 ELSE 1 END; resource uuid;
BEGIN
 IF TG_TABLE_NAME='creator_follows' THEN
  resource:=COALESCE(NEW.creator_id,OLD.creator_id);
  UPDATE public.creator_profiles SET follower_count=follower_count+delta WHERE id=resource;
 ELSIF TG_TABLE_NAME='video_comments' THEN
  resource:=COALESCE(NEW.video_id,OLD.video_id);
  delta:=CASE WHEN TG_OP<>'DELETE' AND NEW.moderation_status='published' THEN 1 ELSE 0 END
        -CASE WHEN TG_OP<>'INSERT' AND OLD.moderation_status='published' THEN 1 ELSE 0 END;
  IF delta<>0 THEN UPDATE public.videos SET comment_count=comment_count+delta WHERE id=resource; END IF;
 ELSE
  resource:=COALESCE(NEW.video_id,OLD.video_id);
  IF TG_TABLE_NAME='video_likes' THEN UPDATE public.videos SET like_count=like_count+delta WHERE id=resource;
  ELSE UPDATE public.videos SET save_count=save_count+delta WHERE id=resource; END IF;
 END IF;
 RETURN NULL;
END $$;
CREATE TRIGGER count_video_likes AFTER INSERT OR DELETE ON public.video_likes FOR EACH ROW EXECUTE FUNCTION public.video_engagement_counts();
CREATE TRIGGER count_video_saves AFTER INSERT OR DELETE ON public.video_saves FOR EACH ROW EXECUTE FUNCTION public.video_engagement_counts();
CREATE TRIGGER count_video_follows AFTER INSERT OR DELETE ON public.creator_follows FOR EACH ROW EXECUTE FUNCTION public.video_engagement_counts();
CREATE TRIGGER count_video_comments AFTER INSERT OR DELETE OR UPDATE OF moderation_status ON public.video_comments
 FOR EACH ROW EXECUTE FUNCTION public.video_engagement_counts();

CREATE FUNCTION public.video_viewer_action(p_actor uuid,p_video uuid,p_action text,p_enabled boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT public.video_visible(p_video,p_actor) THEN RETURN NULL; END IF;
 CASE p_action
 WHEN 'like' THEN
   IF p_enabled THEN INSERT INTO public.video_likes(video_id,user_id) VALUES(p_video,p_actor) ON CONFLICT DO NOTHING;
   ELSE DELETE FROM public.video_likes WHERE video_id=p_video AND user_id=p_actor; END IF;
 WHEN 'save' THEN
   IF p_enabled THEN INSERT INTO public.video_saves(video_id,user_id) VALUES(p_video,p_actor) ON CONFLICT DO NOTHING;
   ELSE DELETE FROM public.video_saves WHERE video_id=p_video AND user_id=p_actor; END IF;
 WHEN 'hide' THEN
   IF p_enabled THEN INSERT INTO public.video_hidden(user_id,video_id) VALUES(p_actor,p_video) ON CONFLICT DO NOTHING;
   ELSE DELETE FROM public.video_hidden WHERE video_id=p_video AND user_id=p_actor; END IF;
 ELSE RAISE invalid_parameter_value;
 END CASE;
 RETURN (SELECT jsonb_build_object('id',id,'likes',like_count,'saves',save_count,'enabled',p_enabled) FROM public.videos WHERE id=p_video);
END $$;

CREATE FUNCTION public.video_creator_relationship(p_actor uuid,p_creator uuid,p_action text,p_enabled boolean,p_request text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE c public.creator_profiles;
BEGIN
 SELECT * INTO c FROM public.creator_profiles WHERE id=p_creator;
 IF NOT FOUND OR c.user_id=p_actor THEN RETURN NULL; END IF;
 -- Serialize both directions so a follow cannot be committed concurrently with a block.
 PERFORM 1 FROM public.profiles WHERE id IN (p_actor,c.user_id) ORDER BY id FOR UPDATE;
 IF p_action='block' THEN
  IF p_enabled THEN
   INSERT INTO public.video_user_blocks(user_id,blocked_user_id) VALUES(p_actor,c.user_id) ON CONFLICT DO NOTHING;
   DELETE FROM public.creator_follows f USING public.creator_profiles target
   WHERE target.id=f.creator_id AND ((f.follower_user_id=p_actor AND target.user_id=c.user_id)
      OR (f.follower_user_id=c.user_id AND target.user_id=p_actor));
  ELSE DELETE FROM public.video_user_blocks WHERE user_id=p_actor AND blocked_user_id=c.user_id; END IF;
  PERFORM public.identity_audit(p_actor,CASE WHEN p_enabled THEN 'video.account.blocked' ELSE 'video.account.unblocked' END,'creator_profile',c.id,p_request);
 ELSIF p_action='mute' THEN
  IF p_enabled THEN INSERT INTO public.video_creator_mutes(user_id,creator_id) VALUES(p_actor,c.id) ON CONFLICT DO NOTHING;
  ELSE DELETE FROM public.video_creator_mutes WHERE user_id=p_actor AND creator_id=c.id; END IF;
 ELSIF p_action='follow' THEN
  IF NOT c.is_active OR c.verification_status<>'approved' OR public.video_pair_blocked(p_actor,c.user_id)
    OR NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=c.user_id AND p.account_status='active') THEN RETURN NULL; END IF;
  IF p_enabled THEN
   INSERT INTO public.creator_follows(creator_id,follower_user_id) VALUES(c.id,p_actor) ON CONFLICT DO NOTHING;
   IF FOUND AND COALESCE((SELECT follow_notifications FROM public.video_creator_preferences WHERE user_id=c.user_id),true) THEN
    INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
    VALUES(c.user_id,'system','New creator follower','Someone followed your TailorPath creator profile.',
      '/creators/'||c.handle,jsonb_build_object('creatorId',c.id));
   END IF;
  ELSE DELETE FROM public.creator_follows WHERE creator_id=c.id AND follower_user_id=p_actor; END IF;
 ELSE RAISE invalid_parameter_value;
 END IF;
 RETURN (SELECT jsonb_build_object('id',id,'followers',follower_count,'enabled',p_enabled) FROM public.creator_profiles WHERE id=c.id);
END $$;

CREATE FUNCTION public.video_comment_command(p_actor uuid,p_video uuid,p_comment uuid,p_key uuid,p jsonb,p_trace text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE v public.videos; c public.video_comments; p_parent uuid:=(p->>'parentId')::uuid;
 verb text:=p->>'action'; cached jsonb; scope text:='video.comment'; target_creator uuid; recipient uuid;
BEGIN
 IF verb='create' THEN
   cached:=public.commerce_begin_command(p_actor,scope,p_key,p||jsonb_build_object('videoId',p_video));
   IF cached IS NOT NULL THEN RETURN cached; END IF;
 ELSE
   SELECT * INTO c FROM public.video_comments WHERE id=p_comment;
   IF NOT FOUND THEN RETURN NULL; END IF;
   p_video:=c.video_id;
 END IF;
 SELECT * INTO v FROM public.videos WHERE id=p_video FOR UPDATE;
 IF verb<>'create' THEN SELECT * INTO c FROM public.video_comments WHERE id=p_comment FOR UPDATE; END IF;
 SELECT user_id INTO target_creator FROM public.creator_profiles WHERE id=v.creator_id;
 IF NOT public.video_visible(p_video,p_actor) OR (c.user_id IS NOT NULL AND public.video_pair_blocked(p_actor,c.user_id)) THEN RETURN NULL; END IF;
 IF verb='create' THEN
   IF NOT v.comments_enabled THEN RAISE EXCEPTION 'Comments are closed on this video.' USING ERRCODE='TP409'; END IF;
   IF p_parent IS NOT NULL THEN
     SELECT user_id INTO recipient FROM public.video_comments WHERE id=p_parent AND video_id=p_video AND parent_comment_id IS NULL
       AND moderation_status='published' AND NOT public.video_pair_blocked(p_actor,user_id);
     IF NOT FOUND THEN RAISE EXCEPTION 'Choose a visible top-level comment.' USING ERRCODE='TP409'; END IF;
   ELSE recipient:=target_creator; END IF;
   INSERT INTO public.video_comments(video_id,user_id,parent_comment_id,body) VALUES(p_video,p_actor,p_parent,p->>'body') RETURNING * INTO c;
   IF recipient<>p_actor THEN
    INSERT INTO public.notifications(user_id,category,title,body,deep_link,payload)
    VALUES(recipient,'system',CASE WHEN p_parent IS NULL THEN 'New video comment' ELSE 'Reply to a video comment' END,
      'Open the video to view the discussion.','/videos/'||p_video,jsonb_build_object('videoId',p_video));
   END IF;
   RETURN public.commerce_end_command(p_actor,scope,p_key,jsonb_build_object('id',c.id));
 ELSIF verb IN ('edit','delete') AND c.user_id=p_actor AND c.moderation_status='published' THEN
   IF verb='edit' THEN UPDATE public.video_comments SET body=p->>'body',updated_at=now() WHERE id=c.id;
   ELSE UPDATE public.video_comments SET moderation_status='hidden',body='Comment removed',pinned=false,updated_at=now() WHERE id=c.id; END IF;
 ELSIF verb='pin' AND target_creator=p_actor AND c.moderation_status='published' AND c.parent_comment_id IS NULL THEN
   UPDATE public.video_comments SET pinned=false WHERE video_id=p_video AND pinned;
   UPDATE public.video_comments SET pinned=(p->>'enabled')::boolean WHERE id=c.id;
 ELSIF verb='like' AND c.moderation_status='published' THEN
   IF (p->>'enabled')::boolean THEN INSERT INTO public.video_comment_likes VALUES(c.id,p_actor) ON CONFLICT DO NOTHING;
   ELSE DELETE FROM public.video_comment_likes WHERE comment_id=c.id AND user_id=p_actor; END IF;
 ELSE RAISE insufficient_privilege;
 END IF;
 IF verb IN ('edit','delete','pin') THEN PERFORM public.identity_audit(p_actor,'video.comment.'||verb,'video_comment',c.id,p_trace); END IF;
 RETURN jsonb_build_object('id',c.id);
END $$;

CREATE FUNCTION public.video_save_preferences(p_actor uuid,p jsonb) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 INSERT INTO public.video_creator_preferences(user_id,preferred_languages,interests,personalization_enabled,followers_visible,follow_notifications)
 VALUES(p_actor,ARRAY(SELECT jsonb_array_elements_text(p->'languages')),ARRAY(SELECT jsonb_array_elements_text(p->'interests')),
     (p->>'personalization')::boolean,(p->>'followersVisible')::boolean,(p->>'followNotifications')::boolean)
 ON CONFLICT(user_id) DO UPDATE SET preferred_languages=EXCLUDED.preferred_languages,interests=EXCLUDED.interests,
   personalization_enabled=EXCLUDED.personalization_enabled,followers_visible=EXCLUDED.followers_visible,follow_notifications=EXCLUDED.follow_notifications
 RETURNING jsonb_build_object('personalization',personalization_enabled)
$$;

REVOKE ALL ON FUNCTION public.video_engagement_counts(),public.video_viewer_action(uuid,uuid,text,boolean),
 public.video_creator_relationship(uuid,uuid,text,boolean,text),public.video_comment_command(uuid,uuid,uuid,uuid,jsonb,text),
 public.video_save_preferences(uuid,jsonb) FROM PUBLIC,anon,authenticated;
DO $migration$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN
  CREATE POLICY video_comment_like_api ON public.video_comment_likes FOR SELECT TO tailorpath_api USING (true);
  GRANT SELECT ON public.video_comment_likes TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.video_viewer_action(uuid,uuid,text,boolean),public.video_creator_relationship(uuid,uuid,text,boolean,text),
   public.video_comment_command(uuid,uuid,uuid,uuid,jsonb,text),public.video_save_preferences(uuid,jsonb) TO tailorpath_api;
 END IF;
END
$migration$;
