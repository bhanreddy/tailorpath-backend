-- Platform access uses the identity RBAC catalog. A platform role has no implicit permissions.
INSERT INTO public.roles(code,name,description,scope) VALUES
 ('partner_operator','Partner operations manager','Review partner applications','platform_ops'),
 ('commerce_operator','Commerce administrator','Catalog and commerce operations','platform_ops'),
 ('service_operator','Service operations manager','Service operations and dispatch','platform_ops'),
 ('cad_reviewer','CAD reviewer','Review CAD template evidence','platform_ops'),
 ('admin_org_reviewer','Organization reviewer','Read a specifically assigned organization summary','platform_ops'),
 ('admin_access_requester','Access requester','Submit administrative role changes','platform_ops'),
 ('admin_access_reviewer','Access reviewer','Review and decide administrative role changes','platform_ops'),
 ('admin_access_executor','Access executor','Execute independently approved role changes','platform_ops'),
 ('admin_auditor','Administrative auditor','Read administrative governance audit events','platform_ops')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.permissions(code,domain,description) VALUES
 ('platform.admin','platform','Manage platform publishing policy'),
 ('users.sensitive.read','users','Read verified contact data for identity operations'),
 ('admin.organization.read','admin','Read minimal organization summary within an explicit assignment'),
 ('admin.roles.request','admin','Request changes to operational administrative roles'),
 ('admin.roles.review','admin','Review and decide operational administrative role changes'),
 ('admin.roles.execute','admin','Execute independently approved administrative role changes'),
 ('admin.audit.read','admin','Inspect administrative access audit events')
ON CONFLICT (code) DO NOTHING;

WITH grants(role,permission) AS (VALUES
 ('super_admin','platform.admin'),('super_admin','users.sensitive.read'),
 ('super_admin','admin.organization.read'),('super_admin','admin.roles.request'),('super_admin','admin.audit.read'),
 ('admin','users.sensitive.read'),
 ('partner_operator','partners.approve'),
 ('commerce_operator','marketplace.manage'),('commerce_operator','commerce.operations'),
 ('service_operator','service.operations'),
 ('cad_reviewer','cad.templates.review'),
 ('admin_org_reviewer','admin.organization.read'),
 ('admin_access_requester','admin.roles.request'),
 ('admin_access_reviewer','admin.roles.review'),
 ('admin_access_executor','admin.roles.execute'),
 ('admin_auditor','admin.audit.read')
)
INSERT INTO public.role_permissions(role_id,permission_id)
 SELECT r.id,p.id FROM grants g JOIN public.roles r ON r.code=g.role
 JOIN public.permissions p ON p.code=g.permission ON CONFLICT DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
 SELECT r.id,p.id FROM public.roles r CROSS JOIN public.permissions p
 WHERE r.scope='platform_ops' AND p.code='admin.access' ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION public.identity_has_permission(p_user uuid,p_permission text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS (
   SELECT 1 FROM public.user_roles ur
   JOIN public.roles r ON r.id=ur.role_id AND r.scope IN ('global','platform_ops')
   JOIN public.profiles p ON p.id=ur.user_id AND p.account_status='active'
   JOIN public.role_permissions rp ON rp.role_id=ur.role_id
   JOIN public.permissions perm ON perm.id=rp.permission_id
   WHERE ur.user_id=p_user AND ur.is_active AND ur.grant_status='approved'
     AND ur.organization_id IS NULL AND perm.code=p_permission
 )
$$;

-- Administrative projections live behind the Express authorization boundary.
ALTER POLICY profiles_self_read ON public.profiles USING (id=public.app_current_user_id());
ALTER POLICY orders_owner_read ON public.orders USING (user_id=public.app_current_user_id());
ALTER POLICY vendor_orders_participant_read ON public.vendor_orders USING (
 EXISTS (SELECT 1 FROM public.orders o WHERE o.id=vendor_orders.order_id AND o.user_id=public.app_current_user_id())
 OR EXISTS (SELECT 1 FROM public.vendors v WHERE v.id=vendor_orders.vendor_id AND public.app_is_org_member(public.app_current_user_id(),v.organization_id))
);
ALTER POLICY service_bookings_participant_read ON public.service_bookings USING (
 customer_id=public.app_current_user_id() OR EXISTS (
   SELECT 1 FROM public.booking_assignments ba JOIN public.technicians t ON t.id=ba.technician_id
   WHERE ba.booking_id=service_bookings.id AND t.user_id=public.app_current_user_id()
 )
);

-- Remove the earlier role-code fallback from the publisher configuration command.
CREATE OR REPLACE FUNCTION public.video_set_publisher_policy(p_actor uuid,p_type text,p_enabled boolean,p_trace text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT public.identity_has_permission(p_actor,'platform.admin') THEN RAISE insufficient_privilege; END IF;
 UPDATE public.video_publishing_policy SET enabled=p_enabled WHERE publisher_type=p_type;
 IF NOT FOUND THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'video.publisher_policy.updated','publisher_policy',NULL,p_trace);
 RETURN jsonb_build_object('publisherType',p_type,'enabled',p_enabled);
END $$;

CREATE TABLE public.admin_session_revocations (
 session_id uuid PRIMARY KEY,
 user_id uuid NOT NULL REFERENCES public.profiles(id),
 reason text NOT NULL CHECK (char_length(reason) BETWEEN 3 AND 480),
 revoked_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.admin_access_suspensions (
 user_id uuid PRIMARY KEY REFERENCES public.profiles(id),
 reason text NOT NULL CHECK (char_length(reason) BETWEEN 3 AND 480),
 suspended_at timestamptz NOT NULL DEFAULT now(),
 restored_at timestamptz
);

ALTER TABLE public.admin_session_revocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_access_suspensions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.admin_session_revocations,public.admin_access_suspensions FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.admin_has_permission(p_user uuid,p_permission text,p_org uuid DEFAULT NULL)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT NOT EXISTS (SELECT 1 FROM public.admin_access_suspensions WHERE user_id=p_user AND restored_at IS NULL)
 AND EXISTS (
   SELECT 1 FROM public.user_roles ur
   JOIN public.roles r ON r.id=ur.role_id AND r.scope='platform_ops'
   JOIN public.profiles p ON p.id=ur.user_id AND p.account_status='active'
   JOIN public.role_permissions rp ON rp.role_id=ur.role_id
   JOIN public.permissions perm ON perm.id=rp.permission_id AND perm.code=p_permission
   JOIN auth.users au ON au.id=p.id
   WHERE ur.user_id=p_user AND ur.is_active AND ur.grant_status='approved'
     AND to_jsonb(au)->>'deleted_at' IS NULL
     AND COALESCE((to_jsonb(au)->>'banned_until')::timestamptz <= now(),true)
     AND ((ur.organization_id IS NULL AND r.code<>'admin_org_reviewer') OR
       (ur.organization_id=p_org AND r.code='admin_org_reviewer'
        AND EXISTS (SELECT 1 FROM public.organizations o WHERE o.id=p_org AND o.is_active)))
 )
$$;

CREATE FUNCTION public.admin_has_workspace(p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT public.admin_has_permission(p_user,'admin.access') OR EXISTS (
   SELECT 1 FROM public.user_roles ur
   WHERE ur.user_id=p_user AND ur.organization_id IS NOT NULL AND ur.is_active
     AND public.admin_has_permission(p_user,'admin.organization.read',ur.organization_id)
 )
$$;

CREATE FUNCTION public.admin_has_verified_totp(p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS (
  SELECT 1 FROM auth.mfa_factors f WHERE f.user_id=p_user AND f.factor_type='totp' AND f.status='verified'
 )
$$;

CREATE FUNCTION public.admin_session_state(p_user uuid,p_session uuid)
RETURNS TABLE(issued_at timestamptz, expires_at timestamptz, totp_verified boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT s.created_at,least(s.created_at+interval '8 hours',s.not_after),public.admin_has_verified_totp(s.user_id)
 FROM auth.sessions s WHERE s.user_id=p_user AND s.id=p_session
 AND least(s.created_at+interval '8 hours',s.not_after)>now()
 AND NOT EXISTS (SELECT 1 FROM public.admin_session_revocations WHERE session_id=s.id)
 AND NOT EXISTS (SELECT 1 FROM public.admin_access_suspensions a WHERE a.user_id=s.user_id
   AND (a.restored_at IS NULL OR s.created_at<=a.restored_at))
 AND public.admin_has_workspace(p_user)
$$;

CREATE FUNCTION public.admin_audit_event(p_actor uuid,p_action text,p_entity text,p_id uuid,p_request text,p_after jsonb)
RETURNS void LANGUAGE sql SET search_path=pg_catalog,public AS $$
 INSERT INTO public.audit_logs(actor_user_id,actor_role,action,entity_type,entity_id,request_id,after_state)
 VALUES (p_actor,(SELECT string_agg(r.code,',' ORDER BY r.code)
   FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id
   WHERE ur.user_id=p_actor AND ur.organization_id IS NULL AND ur.is_active AND ur.grant_status='approved' AND r.scope='platform_ops'),
  p_action,p_entity,p_id,p_request,p_after)
$$;

-- The database custodian owns account-wide administrative access suspension and restoration.
CREATE FUNCTION public.admin_set_access_suspension(p_actor uuid,p_target uuid,p_suspend boolean,p_reason text,p_request text)
RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF p_actor=p_target OR NOT public.admin_has_permission(p_actor,'platform.admin')
   OR NULLIF(btrim(p_request),'') IS NULL OR COALESCE(char_length(btrim(p_reason)),0) NOT BETWEEN 3 AND 480
 THEN RAISE insufficient_privilege; END IF;
 IF p_suspend THEN
   INSERT INTO public.admin_access_suspensions(user_id,reason) VALUES(p_target,btrim(p_reason))
   ON CONFLICT (user_id) DO UPDATE SET reason=EXCLUDED.reason,suspended_at=now(),restored_at=NULL
    WHERE public.admin_access_suspensions.restored_at IS NOT NULL;
 ELSE
   UPDATE public.admin_access_suspensions SET restored_at=clock_timestamp()
    WHERE user_id=p_target AND restored_at IS NULL;
 END IF;
 IF NOT FOUND THEN RETURN false; END IF;
 PERFORM public.admin_audit_event(p_actor,CASE WHEN p_suspend THEN 'admin.access.suspended' ELSE 'admin.access.restored' END,
  'profile',p_target,p_request,jsonb_build_object('reason',btrim(p_reason),'suspended',p_suspend));
 RETURN true;
END $$;

CREATE FUNCTION public.admin_revoke_session(p_user uuid,p_session uuid,p_reason text,p_request text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM public.admin_session_state(p_user,p_session)) THEN RAISE insufficient_privilege; END IF;
 INSERT INTO public.admin_session_revocations(session_id,user_id,reason)
 VALUES (p_session,p_user,p_reason) ON CONFLICT DO NOTHING;
 IF FOUND THEN
   PERFORM public.admin_audit_event(p_user,'admin.session.revoked','admin_session',p_session,p_request,jsonb_build_object('reason',p_reason));
 END IF;
 RETURN true;
END $$;

CREATE INDEX idx_admin_profile_name_search ON public.profiles USING gin (lower(full_name) gin_trgm_ops);
CREATE INDEX idx_admin_profile_email_search ON public.profiles USING gin (lower(email) gin_trgm_ops) WHERE email IS NOT NULL;

-- The existing identity workflows retain ownership of customer and partner role transitions.
ALTER FUNCTION public.identity_org_action(uuid,uuid,text,uuid,jsonb,text) SECURITY DEFINER;
ALTER FUNCTION public.identity_partner_transition(uuid,uuid,text,text,jsonb,text) SECURITY DEFINER;
ALTER FUNCTION public.identity_privacy_process(uuid,uuid,text,text,text) SECURITY DEFINER;

REVOKE ALL ON FUNCTION public.admin_has_permission(uuid,text,uuid),public.admin_has_workspace(uuid),
 public.admin_session_state(uuid,uuid),public.admin_revoke_session(uuid,uuid,text,text),public.admin_has_verified_totp(uuid),
 public.admin_audit_event(uuid,text,text,uuid,text,jsonb),public.admin_set_access_suspension(uuid,uuid,boolean,text,text)
 FROM PUBLIC,anon,authenticated;

DO $$ BEGIN
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
   REVOKE INSERT,UPDATE,DELETE,TRUNCATE ON public.user_roles,public.role_permissions,public.roles FROM tailorpath_api;
   REVOKE UPDATE,DELETE,TRUNCATE ON public.audit_logs FROM tailorpath_api;
   GRANT EXECUTE ON FUNCTION public.admin_has_permission(uuid,text,uuid),public.admin_has_workspace(uuid),
    public.admin_session_state(uuid,uuid),public.admin_revoke_session(uuid,uuid,text,text) TO tailorpath_api;
 END IF;
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   REVOKE UPDATE,DELETE,TRUNCATE ON public.audit_logs FROM tailorpath_worker;
 END IF;
END $$;
