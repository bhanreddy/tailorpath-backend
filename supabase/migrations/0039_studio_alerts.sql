CREATE INDEX studio_trial_reminders ON public.appointments(scheduled_at,id) WHERE status='scheduled' AND appointment_type='trial';
CREATE INDEX studio_overdue_reminders ON public.tailoring_orders(delivery_due_at,id) WHERE status NOT IN ('draft','cancelled','delivered') AND commercial_snapshot IS NOT NULL;
CREATE TABLE public.studio_alerts (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 business_id uuid NOT NULL REFERENCES public.tailor_businesses(id) ON DELETE RESTRICT,
 kind text NOT NULL CHECK(kind IN ('trial_soon','order_overdue','low_stock')),
 resource_id uuid NOT NULL,occurrence text NOT NULL,created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(kind,resource_id,occurrence)
);
CREATE INDEX studio_alerts_business ON public.studio_alerts(business_id,created_at DESC,id);
ALTER TABLE public.studio_alerts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.studio_alerts FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.studio_staff_notice() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE recipient uuid; organization uuid;
BEGIN
 IF NEW.garment_id IS NULL THEN RETURN NEW; END IF;
 SELECT s.user_id,b.organization_id INTO recipient,organization FROM public.tailor_staff s
 JOIN public.tailor_businesses b ON b.id=s.tailor_business_id WHERE s.id=NEW.staff_id AND s.is_active;
 IF recipient IS NOT NULL AND public.app_is_org_member(recipient,organization)
  AND COALESCE((SELECT studio_reminders FROM public.notification_preferences WHERE user_id=recipient),true) THEN
  INSERT INTO public.notifications(user_id,category,title,body,deep_link)
  VALUES(recipient,'studio','A Studio task was assigned','Open the appropriate Studio workspace to review your assignments.','/identity/workspaces');
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER studio_staff_assignment_notice AFTER INSERT ON public.staff_assignments
 FOR EACH ROW EXECUTE FUNCTION public.studio_staff_notice();

CREATE FUNCTION public.studio_collect_alerts() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 INSERT INTO public.studio_alerts(business_id,kind,resource_id,occurrence)
 SELECT candidates.business_id,candidates.kind,candidates.id,candidates.occurrence FROM (
  SELECT a.tailor_business_id AS business_id,'trial_soon' AS kind,a.id,extract(epoch FROM a.scheduled_at)::text AS occurrence
   FROM public.appointments a WHERE a.status='scheduled' AND a.appointment_type='trial' AND a.scheduled_at BETWEEN now() AND now()+interval '24 hours'
  UNION ALL
  SELECT o.tailor_business_id,'order_overdue',o.id,extract(epoch FROM o.delivery_due_at)::text
   FROM public.tailoring_orders o WHERE o.delivery_due_at<now() AND o.status NOT IN ('draft','cancelled','delivered') AND o.commercial_snapshot IS NOT NULL
  UNION ALL
  SELECT i.tailor_business_id,'low_stock',i.id,(now() AT TIME ZONE 'Asia/Kolkata')::date::text
   FROM public.tailor_inventory i WHERE i.qty_on_hand-i.reserved_qty<=i.reorder_level
 ) candidates JOIN public.tailor_businesses t ON t.id=candidates.business_id JOIN public.organizations o ON o.id=t.organization_id
 WHERE o.is_active AND o.verification_status='approved' AND COALESCE((t.studio_settings->>'internalAlerts')::boolean,true)
 ON CONFLICT(kind,resource_id,occurrence) DO NOTHING;
END $$;

REVOKE ALL ON FUNCTION public.studio_staff_notice(),public.studio_collect_alerts() FROM PUBLIC,anon,authenticated;
DO $$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_api') THEN GRANT SELECT ON public.studio_alerts TO tailorpath_api; END IF;
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='tailorpath_worker') THEN GRANT EXECUTE ON FUNCTION public.studio_collect_alerts() TO tailorpath_worker; END IF;
END $$;
