-- A Firebase token belongs to the account currently using the installation.
-- Keep previous duplicate rows for reference, but only the newest can receive a push.
WITH duplicates AS (
  SELECT id, row_number() OVER (PARTITION BY token ORDER BY last_seen_at DESC, id DESC) AS position
  FROM public.device_tokens WHERE provider = 'fcm' AND platform = 'android' AND is_active
)
UPDATE public.device_tokens d SET is_active = false
FROM duplicates r WHERE r.id = d.id AND r.position > 1;

CREATE UNIQUE INDEX device_tokens_fcm_android_active_token
  ON public.device_tokens (token) WHERE provider = 'fcm' AND platform = 'android' AND is_active;

CREATE INDEX device_tokens_fcm_android_owner_seen
  ON public.device_tokens (user_id, last_seen_at) WHERE provider = 'fcm' AND platform = 'android' AND is_active;

CREATE FUNCTION public.android_push_allowed(p_category text, p_preferences public.notification_preferences)
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, public AS $$
  SELECT p_preferences.push_enabled AND CASE p_category
    WHEN 'order' THEN p_preferences.order_updates
    WHEN 'quote' THEN p_preferences.order_updates
    WHEN 'booking' THEN p_preferences.booking_updates
    WHEN 'studio' THEN p_preferences.studio_reminders
    ELSE true
  END
$$;

CREATE FUNCTION public.queue_android_notification()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
  IF NEW.payload->>'marketing' = 'true' THEN RETURN NEW; END IF;
  INSERT INTO public.background_jobs (job_type, payload)
  SELECT 'notifications.android_delivery', jsonb_build_object('notificationId', NEW.id, 'deviceId', d.id)
  FROM public.device_tokens d
  JOIN public.notification_preferences p ON p.user_id = d.user_id
  WHERE d.user_id = NEW.user_id AND d.provider = 'fcm' AND d.platform = 'android' AND d.is_active
    AND d.last_seen_at > now() - interval '60 days' AND public.android_push_allowed(NEW.category, p);
  RETURN NEW;
END $$;

CREATE TRIGGER queue_android_notification
  AFTER INSERT ON public.notifications FOR EACH ROW EXECUTE FUNCTION public.queue_android_notification();

REVOKE ALL ON FUNCTION public.android_push_allowed(text,public.notification_preferences),
  public.queue_android_notification() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON public.device_tokens FROM anon, authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'tailorpath_api') THEN
    GRANT UPDATE ON public.device_tokens TO tailorpath_api;
    GRANT EXECUTE ON FUNCTION public.android_push_allowed(text,public.notification_preferences),
      public.queue_android_notification() TO tailorpath_api;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'tailorpath_worker') THEN
    GRANT SELECT (id, user_id, category, created_at, read_at) ON public.notifications TO tailorpath_worker;
    GRANT SELECT (id, account_status) ON public.profiles TO tailorpath_worker;
    GRANT SELECT ON public.notification_preferences TO tailorpath_worker;
    GRANT SELECT, UPDATE (is_active) ON public.device_tokens TO tailorpath_worker;
    GRANT EXECUTE ON FUNCTION public.android_push_allowed(text,public.notification_preferences) TO tailorpath_worker;
  END IF;
END $$;
