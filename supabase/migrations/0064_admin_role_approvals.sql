CREATE TABLE public.admin_role_changes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 request_key uuid NOT NULL,
 target_user_id uuid NOT NULL REFERENCES public.profiles(id),
 role_id uuid NOT NULL REFERENCES public.roles(id),
 organization_id uuid REFERENCES public.organizations(id),
 operation text NOT NULL CHECK (operation IN ('grant','revoke')),
 request_reason text NOT NULL CHECK (char_length(request_reason) BETWEEN 3 AND 480),
 requested_by uuid NOT NULL REFERENCES public.profiles(id),
 reviewed_by uuid REFERENCES public.profiles(id),
 approved_by uuid REFERENCES public.profiles(id),
 executed_by uuid REFERENCES public.profiles(id),
 state text NOT NULL DEFAULT 'pending_review' CHECK (state IN (
  'pending_review','escalated','reviewed','approved','rejected','revision_requested','expired','stale','executed'
 )),
 expected_grant_id uuid,
 expected_grant_updated_at timestamptz,
 expected_grant_active boolean,
 permission_version text[] NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),
 expires_at timestamptz NOT NULL DEFAULT (now()+interval '24 hours'),
 UNIQUE(requested_by,request_key),
 CHECK (target_user_id IS DISTINCT FROM requested_by),
 CHECK (reviewed_by IS NULL OR (reviewed_by<>requested_by AND reviewed_by<>target_user_id)),
 CHECK (approved_by IS NULL OR (approved_by<>requested_by AND approved_by<>target_user_id AND approved_by IS NOT DISTINCT FROM reviewed_by)),
 CHECK (executed_by IS NULL OR (executed_by<>approved_by AND executed_by<>requested_by AND executed_by<>target_user_id))
);

CREATE INDEX idx_admin_role_changes_requester ON public.admin_role_changes(requested_by,id);
CREATE INDEX idx_admin_role_change_audit ON public.audit_logs(id) WHERE action LIKE 'admin.%';
ALTER TABLE public.admin_role_changes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.admin_role_changes FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.admin_protect_role_change_terms()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF (OLD.id,OLD.request_key,OLD.target_user_id,OLD.role_id,OLD.organization_id,OLD.operation,
     OLD.request_reason,OLD.requested_by,OLD.expected_grant_id,OLD.expected_grant_updated_at,
     OLD.expected_grant_active,OLD.permission_version,OLD.created_at,OLD.expires_at)
    IS DISTINCT FROM
    (NEW.id,NEW.request_key,NEW.target_user_id,NEW.role_id,NEW.organization_id,NEW.operation,
     NEW.request_reason,NEW.requested_by,NEW.expected_grant_id,NEW.expected_grant_updated_at,
     NEW.expected_grant_active,NEW.permission_version,NEW.created_at,NEW.expires_at)
 THEN RAISE EXCEPTION 'Role change terms are immutable' USING ERRCODE='TP409'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_admin_protect_role_change_terms BEFORE UPDATE ON public.admin_role_changes
 FOR EACH ROW EXECUTE FUNCTION public.admin_protect_role_change_terms();

CREATE FUNCTION public.admin_role_permission_version(p_role uuid)
RETURNS text[] LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT ARRAY(SELECT p.code FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id
  WHERE rp.role_id=p_role ORDER BY p.code)
$$;

CREATE FUNCTION public.admin_role_change_view(item public.admin_role_changes, p_role text)
RETURNS jsonb LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT jsonb_build_object(
  'id',item.id,'targetUserId',item.target_user_id,'role',p_role,'organizationId',item.organization_id,
  'operation',item.operation,'reason',item.request_reason,'permissionVersion',item.permission_version,
  'status',CASE WHEN item.expires_at<=now() AND item.state IN ('pending_review','escalated','reviewed','approved') THEN 'expired' ELSE item.state END,
  'requestedBy',item.requested_by,'reviewedBy',item.reviewed_by,'approvedBy',item.approved_by,'executedBy',item.executed_by,
  'createdAt',item.created_at,'expiresAt',item.expires_at)
$$;

CREATE FUNCTION public.admin_request_role_change(
 p_actor uuid,p_target uuid,p_code text,p_org uuid,p_operation text,p_reason text,p_key uuid,p_request text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE item public.admin_role_changes; assigned public.user_roles; role_key uuid; has_active_target boolean;
BEGIN
 IF NOT public.admin_has_permission(p_actor,'admin.roles.request') OR p_actor=p_target THEN RAISE insufficient_privilege; END IF;
 -- Access governance and bootstrap roles are provisioned by the database custodian.
 SELECT id INTO role_key FROM public.roles WHERE code=p_code AND scope='platform_ops'
  AND (code='admin_org_reviewer')=(p_org IS NOT NULL)
  AND code IN ('support_agent','content_moderator','finance_operator','marketplace_ops',
   'partner_operator','commerce_operator','service_operator','cad_reviewer','admin_org_reviewer','admin_auditor');
 IF NOT FOUND THEN RAISE EXCEPTION 'Role cannot be changed through this workflow' USING ERRCODE='TP409'; END IF;

 -- A profile lock serializes requests and executions for a grantee even before a grant exists.
 SELECT account_status='active' INTO has_active_target FROM public.profiles WHERE id=p_target FOR UPDATE;
 IF NOT FOUND OR (p_operation='grant' AND NOT has_active_target) OR (p_org IS NOT NULL AND NOT EXISTS (
   SELECT 1 FROM public.organizations WHERE id=p_org AND (is_active OR p_operation='revoke')
 )) THEN RETURN NULL; END IF;
 SELECT * INTO item FROM public.admin_role_changes WHERE requested_by=p_actor AND request_key=p_key;
 IF FOUND THEN
   IF (item.target_user_id,item.role_id,item.organization_id,item.operation,item.request_reason)
      IS DISTINCT FROM (p_target,role_key,p_org,p_operation,p_reason)
   THEN RAISE EXCEPTION 'Request key belongs to a different role change' USING ERRCODE='TP409'; END IF;
   RETURN public.admin_role_change_view(item,p_code);
 END IF;

 SELECT * INTO assigned FROM public.user_roles WHERE user_id=p_target AND role_id=role_key
  AND organization_id IS NOT DISTINCT FROM p_org;
 IF (p_operation='grant' AND assigned.is_active IS TRUE) OR (p_operation='revoke' AND assigned.is_active IS DISTINCT FROM true)
 THEN RAISE EXCEPTION 'Role grant already has the requested state' USING ERRCODE='TP409'; END IF;

 INSERT INTO public.admin_role_changes (
  request_key,target_user_id,role_id,organization_id,operation,request_reason,requested_by,
  expected_grant_id,expected_grant_updated_at,expected_grant_active,permission_version
 ) VALUES (p_key,p_target,role_key,p_org,p_operation,p_reason,p_actor,
           assigned.id,assigned.updated_at,assigned.is_active,public.admin_role_permission_version(role_key))
 ON CONFLICT (requested_by,request_key) DO NOTHING RETURNING * INTO item;
 IF NOT FOUND THEN RAISE EXCEPTION 'Request key belongs to a different role change' USING ERRCODE='TP409'; END IF;

 PERFORM public.admin_audit_event(p_actor,'admin.role_change.requested','admin_role_change',item.id,p_request,
  jsonb_build_object('targetUserId',p_target,'role',p_code,'organizationId',p_org,'operation',p_operation,'reason',p_reason));
 RETURN public.admin_role_change_view(item,p_code);
END $$;

CREATE FUNCTION public.admin_transition_role_change(p_actor uuid,p_id uuid,p_action text,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE item public.admin_role_changes; assigned public.user_roles; role_code text; next_state text; target_active boolean;
BEGIN
 IF p_action NOT IN ('review','approve','reject','request_revision','escalate','execute')
  OR NOT public.admin_has_permission(p_actor,CASE WHEN p_action='execute' THEN 'admin.roles.execute' ELSE 'admin.roles.review' END)
 THEN RAISE insufficient_privilege; END IF;

 SELECT * INTO item FROM public.admin_role_changes WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_actor IN (item.requested_by,item.target_user_id) THEN RAISE insufficient_privilege; END IF;
 SELECT code INTO role_code FROM public.roles WHERE id=item.role_id;
 IF p_action='execute' AND p_actor=item.approved_by THEN RAISE insufficient_privilege; END IF;
 IF (p_action='execute' AND item.state='executed' AND item.executed_by=p_actor)
  OR (p_action='approve' AND item.state='approved' AND item.approved_by=p_actor AND item.expires_at>clock_timestamp())
  OR (p_action='review' AND item.state='reviewed' AND item.reviewed_by=p_actor AND item.expires_at>clock_timestamp())
 THEN RETURN public.admin_role_change_view(item,role_code); END IF;

 IF item.state IN ('rejected','revision_requested','expired','stale','executed') THEN
   RAISE EXCEPTION 'This role change is closed' USING ERRCODE='TP409';
 END IF;
 IF item.expires_at<=clock_timestamp() THEN
   RAISE EXCEPTION 'Role change approval has expired' USING ERRCODE='TP409';
 END IF;

 CASE p_action
  WHEN 'escalate' THEN
   IF item.state='pending_review' THEN next_state:='escalated'; END IF;
  WHEN 'review' THEN
   IF item.state IN ('pending_review','escalated') THEN next_state:='reviewed'; item.reviewed_by:=p_actor; END IF;
  WHEN 'approve' THEN
   IF item.state='reviewed' AND item.reviewed_by=p_actor THEN next_state:='approved'; item.approved_by:=p_actor; END IF;
  WHEN 'reject' THEN
   IF item.state IN ('pending_review','escalated','reviewed') THEN next_state:='rejected'; END IF;
  WHEN 'request_revision' THEN
   IF item.state IN ('pending_review','escalated','reviewed') THEN next_state:='revision_requested'; END IF;
  WHEN 'execute' THEN
   IF item.state='approved' THEN
     SELECT account_status='active' INTO target_active FROM public.profiles WHERE id=item.target_user_id FOR UPDATE;
     IF NOT public.admin_has_permission(item.approved_by,'admin.roles.review')
      OR NOT public.admin_has_permission(item.requested_by,'admin.roles.request')
      OR NOT public.admin_has_permission(p_actor,'admin.roles.execute') THEN RAISE insufficient_privilege; END IF;
     IF item.expires_at<=clock_timestamp() THEN RAISE EXCEPTION 'Role change approval has expired' USING ERRCODE='TP409'; END IF;
     IF item.operation='grant' AND NOT public.admin_has_verified_totp(item.target_user_id) THEN
       RAISE EXCEPTION 'The target account must verify an authenticator before access can be granted' USING ERRCODE='TP409';
     END IF;

     SELECT * INTO assigned FROM public.user_roles WHERE user_id=item.target_user_id AND role_id=item.role_id
      AND organization_id IS NOT DISTINCT FROM item.organization_id FOR UPDATE;
     next_state:='stale';
     IF (assigned.id,assigned.updated_at,assigned.is_active)
        IS NOT DISTINCT FROM (item.expected_grant_id,item.expected_grant_updated_at,item.expected_grant_active)
      AND public.admin_role_permission_version(item.role_id)=item.permission_version
      AND (item.operation='revoke' OR (target_active AND (item.organization_id IS NULL OR EXISTS (
        SELECT 1 FROM public.organizations WHERE id=item.organization_id AND is_active
      ))))
     THEN
       IF assigned.id IS NULL THEN
         INSERT INTO public.user_roles(user_id,role_id,organization_id,granted_by)
          VALUES (item.target_user_id,item.role_id,item.organization_id,p_actor);
       ELSE
         UPDATE public.user_roles SET is_active=(item.operation='grant'),granted_by=p_actor WHERE id=assigned.id;
       END IF;
       next_state:='executed';
       item.executed_by:=p_actor;
     END IF;
   END IF;
 END CASE;
 IF next_state IS NULL THEN RAISE EXCEPTION 'Role change is not in the required state' USING ERRCODE='TP409'; END IF;
 UPDATE public.admin_role_changes SET state=next_state,reviewed_by=item.reviewed_by,approved_by=item.approved_by,executed_by=item.executed_by
  WHERE id=p_id RETURNING * INTO item;
 PERFORM public.admin_audit_event(p_actor,'admin.role_change.'||next_state,'admin_role_change',p_id,p_request,
  jsonb_build_object('targetUserId',item.target_user_id,'role',role_code,'organizationId',item.organization_id,
   'operation',item.operation,'reason',p_reason));
 RETURN public.admin_role_change_view(item,role_code);
END $$;

CREATE FUNCTION public.admin_list_role_changes(p_actor uuid,p_cursor uuid,p_limit integer)
RETURNS TABLE(id uuid,data jsonb) LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT c.id,public.admin_role_change_view(c,r.code)
 FROM public.admin_role_changes c JOIN public.roles r ON r.id=c.role_id
 WHERE (p_cursor IS NULL OR c.id>p_cursor)
   AND ((c.requested_by=p_actor AND public.admin_has_permission(p_actor,'admin.roles.request'))
     OR public.admin_has_permission(p_actor,'admin.roles.review') OR public.admin_has_permission(p_actor,'admin.roles.execute'))
 ORDER BY c.id LIMIT least(greatest(p_limit,1),101)
$$;

REVOKE ALL ON FUNCTION public.admin_protect_role_change_terms(),public.admin_role_permission_version(uuid),public.admin_role_change_view(public.admin_role_changes,text),
 public.admin_request_role_change(uuid,uuid,text,uuid,text,text,uuid,text),
 public.admin_transition_role_change(uuid,uuid,text,text,text),public.admin_list_role_changes(uuid,uuid,integer) FROM PUBLIC,anon,authenticated;

DO $$ BEGIN
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
   GRANT EXECUTE ON FUNCTION public.admin_request_role_change(uuid,uuid,text,uuid,text,text,uuid,text),
    public.admin_transition_role_change(uuid,uuid,text,text,text),public.admin_list_role_changes(uuid,uuid,integer) TO tailorpath_api;
 END IF;
END $$;
