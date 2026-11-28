-- Phase 02 identity catalog and authorization. No development seed is required.
INSERT INTO public.roles (code,name,description,scope) VALUES
 ('customer','Customer','Personal account','global'),
 ('tailor_owner','Tailor','Approved tailoring business owner','organization'),
 ('boutique_owner','Boutique owner','Approved boutique owner','organization'),
 ('vendor_owner','Vendor','Approved supplier owner','organization'),
 ('technician','Technician','Approved machine service professional','global'),
 ('creator','Creator','Approved educational creator','global'),
 ('trainer','Trainer','Approved trainer','global'),
 ('organization_staff','Organization staff','Organization member','organization'),
 ('support_agent','Support agent','Customer support','platform_ops'),
 ('content_moderator','Content moderator','Content review','platform_ops'),
 ('finance_operator','Finance operator','Financial operations','platform_ops'),
 ('marketplace_ops','Operations manager','Marketplace operations','platform_ops'),
 ('admin','Administrator','Identity administration','platform_ops'),
 ('super_admin','Super administrator','Platform administration','platform_ops')
ON CONFLICT (code) DO NOTHING;

WITH grants(role, permission) AS (VALUES
 ('customer','profile.read'),('customer','profile.update'),('customer','organization.create'),
 ('customer','catalog.read'),('customer','orders.create'),('customer','orders.read.own'),
 ('customer','bookings.create'),('customer','bookings.quote.respond'),
 ('tailor_owner','studio.manage'),('boutique_owner','studio.manage'),
 ('tailor_owner','cad.projects.write'),('boutique_owner','cad.projects.write'),
 ('vendor_owner','catalog.publish'),('vendor_owner','orders.manage'),('technician','bookings.accept'),
 ('creator','content.publish'),('trainer','content.publish'),('finance_operator','finance.view'),
 ('content_moderator','content.moderate'),('support_agent','support.manage'),
 ('marketplace_ops','admin.access'),('marketplace_ops','partners.approve'),
 ('admin','admin.access'),('admin','partners.approve'),('admin','users.read'),('admin','users.suspend'),
 ('admin','organizations.suspend'),('admin','privacy.process'),('admin','finance.view'),
 ('super_admin','admin.access'),('super_admin','partners.approve'),('super_admin','users.read'),
 ('super_admin','users.suspend'),('super_admin','organizations.suspend'),('super_admin','privacy.process'),
 ('super_admin','finance.view')
), inserted AS (
 INSERT INTO public.permissions(code,domain,description)
 SELECT DISTINCT permission,split_part(permission,'.',1),permission FROM grants
 ON CONFLICT (code) DO NOTHING RETURNING id,code
)
INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id FROM grants g JOIN public.roles r ON r.code=g.role
JOIN (SELECT id,code FROM public.permissions UNION ALL SELECT id,code FROM inserted) p ON p.code=g.permission
ON CONFLICT DO NOTHING;

ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS avatar_path text;
ALTER TABLE public.user_preferences ADD COLUMN IF NOT EXISTS currency text NOT NULL DEFAULT 'INR'
 CHECK (currency IN ('INR','USD','EUR','GBP'));
ALTER TABLE public.user_preferences ADD COLUMN IF NOT EXISTS interests text[] NOT NULL DEFAULT '{}';
ALTER TABLE public.notification_preferences ALTER COLUMN whatsapp_enabled SET DEFAULT false;

ALTER TABLE public.user_roles ADD COLUMN IF NOT EXISTS grant_status text NOT NULL DEFAULT 'approved'
 CHECK (grant_status IN ('approved','suspended','revoked'));
ALTER TABLE public.user_roles ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
UPDATE public.user_roles SET grant_status='revoked' WHERE NOT is_active;
CREATE FUNCTION public.identity_sync_role_status()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF NEW.is_active THEN NEW.grant_status:='approved';
 ELSIF NEW.grant_status='approved' THEN NEW.grant_status:='revoked';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_identity_sync_role_status BEFORE INSERT OR UPDATE ON public.user_roles
 FOR EACH ROW EXECUTE FUNCTION public.identity_sync_role_status();
CREATE TRIGGER trg_user_roles_updated_at BEFORE UPDATE ON public.user_roles
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

ALTER TABLE public.addresses ADD COLUMN IF NOT EXISTS locality text;
ALTER TABLE public.addresses ADD COLUMN IF NOT EXISTS is_service_default boolean NOT NULL DEFAULT false;
ALTER TABLE public.addresses ADD CONSTRAINT addresses_coordinates_range CHECK (
 (latitude IS NULL AND longitude IS NULL) OR
 (latitude IS NOT NULL AND longitude IS NOT NULL AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180)
) NOT VALID;
CREATE UNIQUE INDEX IF NOT EXISTS idx_addresses_service_default
 ON public.addresses(user_id) WHERE deleted_at IS NULL AND user_id IS NOT NULL AND is_service_default;
CREATE INDEX IF NOT EXISTS idx_addresses_owner_page ON public.addresses(user_id,id) WHERE deleted_at IS NULL;

CREATE FUNCTION public.identity_keep_address_snapshot()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF to_jsonb(NEW)->TG_ARGV[0] IS DISTINCT FROM to_jsonb(OLD)->TG_ARGV[0] THEN
  RAISE EXCEPTION 'Address snapshots are immutable' USING ERRCODE='42501';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER trg_order_address_snapshot BEFORE UPDATE OF shipping_address_snapshot ON public.orders
 FOR EACH ROW EXECUTE FUNCTION public.identity_keep_address_snapshot('shipping_address_snapshot');
CREATE TRIGGER trg_booking_address_snapshot BEFORE UPDATE OF address_snapshot ON public.service_bookings
 FOR EACH ROW EXECUTE FUNCTION public.identity_keep_address_snapshot('address_snapshot');

ALTER TABLE public.organizations DROP CONSTRAINT IF EXISTS organizations_org_type_check;
ALTER TABLE public.organizations ADD CONSTRAINT organizations_org_type_check CHECK (org_type IN (
 'tailor_business','vendor','local_store','institution','creator_studio','boutique',
 'wholesale_supplier','service_business','training_institute','garment_manufacturer'));
ALTER TABLE public.organizations ADD COLUMN IF NOT EXISTS description text;
ALTER TABLE public.organizations ADD COLUMN IF NOT EXISTS logo_path text;
ALTER TABLE public.organizations ADD COLUMN IF NOT EXISTS business_address jsonb;
ALTER TABLE public.organization_invitations DROP CONSTRAINT IF EXISTS organization_invitations_status_check;
ALTER TABLE public.organization_invitations ADD CONSTRAINT organization_invitations_status_check
 CHECK (status IN ('pending','accepted','expired','revoked','rejected'));
CREATE INDEX IF NOT EXISTS idx_org_invitations_pending ON public.organization_invitations(organization_id,id)
 WHERE status='pending';
CREATE INDEX IF NOT EXISTS idx_org_invitations_recipient ON public.organization_invitations(lower(invitee_email),id)
 WHERE status='pending';

CREATE TABLE public.organization_permissions (
 member_role text NOT NULL,
 permission_code text NOT NULL REFERENCES public.permissions(code),
 PRIMARY KEY(member_role,permission_code)
);
INSERT INTO public.permissions(code,domain,description) VALUES
 ('organization.manage','organization','Edit organization profile'),
 ('organization.members.invite','organization','Invite organization staff'),
 ('organization.members.manage','organization','Manage organization staff')
ON CONFLICT (code) DO NOTHING;
INSERT INTO public.organization_permissions VALUES
 ('owner','organization.manage'),('owner','organization.members.invite'),('owner','organization.members.manage'),
 ('manager','organization.manage'),('manager','organization.members.invite'),('manager','organization.members.manage'),
 ('accountant','finance.view'),('dispatch','orders.manage');

ALTER TABLE public.verification_requests DROP CONSTRAINT IF EXISTS verification_requests_partner_type_check;
ALTER TABLE public.verification_requests ADD CONSTRAINT verification_requests_partner_type_check
 CHECK (partner_type IN ('vendor','technician','tailor_business','creator','local_store','boutique','trainer'));
ALTER TABLE public.verification_requests DROP CONSTRAINT IF EXISTS verification_requests_status_check;
ALTER TABLE public.verification_requests ADD CONSTRAINT verification_requests_status_check CHECK (status IN (
 'draft','submitted','under_review','changes_requested','resubmitted','approved','rejected','suspended','withdrawn','reverification_required'));
ALTER TABLE public.verification_requests ADD COLUMN IF NOT EXISTS creation_key uuid;
CREATE UNIQUE INDEX IF NOT EXISTS idx_verification_creation_key
 ON public.verification_requests(applicant_user_id,creation_key) WHERE creation_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_verification_applicant_page ON public.verification_requests(applicant_user_id,id);
CREATE INDEX IF NOT EXISTS idx_verification_org ON public.verification_requests(organization_id) WHERE organization_id IS NOT NULL;

CREATE TABLE public.partner_application_history (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 application_id uuid NOT NULL REFERENCES public.verification_requests(id),
 actor_user_id uuid NOT NULL REFERENCES public.profiles(id),
 previous_status text NOT NULL,
 next_status text NOT NULL,
 reason text,
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_partner_history_application ON public.partner_application_history(application_id,created_at DESC,id);
CREATE TRIGGER trg_partner_history_immutable BEFORE UPDATE OR DELETE ON public.partner_application_history
 FOR EACH ROW EXECUTE FUNCTION public.prevent_immutable_mutation();

CREATE TABLE public.verification_documents (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 application_id uuid NOT NULL REFERENCES public.verification_requests(id),
 object_path text NOT NULL UNIQUE,
 document_kind text NOT NULL CHECK (document_kind IN ('portfolio','certificate','business_registration')),
 file_type text NOT NULL CHECK (file_type IN ('image/jpeg','image/png','application/pdf')),
 file_size integer NOT NULL CHECK (file_size BETWEEN 1 AND 10485760),
 status text NOT NULL DEFAULT 'uploading' CHECK (status IN ('uploading','available','replaced','removed')),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(),
 retain_until timestamptz
);
CREATE INDEX idx_verification_docs_application ON public.verification_documents(application_id,id);
CREATE INDEX idx_verification_docs_retention ON public.verification_documents(retain_until) WHERE retain_until IS NOT NULL;
CREATE TRIGGER trg_verification_docs_updated_at BEFORE UPDATE ON public.verification_documents
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE public.account_privacy_requests (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 user_id uuid NOT NULL REFERENCES public.profiles(id),
 kind text NOT NULL CHECK (kind IN ('deletion','export')),
 status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested','under_review','retention_review','auth_erasure_queued','ready','completed','denied')),
 resolution text,
 processed_by uuid REFERENCES public.profiles(id),
 export_payload jsonb,
 expires_at timestamptz,
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX idx_privacy_one_open ON public.account_privacy_requests(user_id,kind)
 WHERE status IN ('requested','under_review','retention_review','auth_erasure_queued','ready');
CREATE INDEX idx_privacy_owner ON public.account_privacy_requests(user_id,id);
CREATE INDEX idx_privacy_queue ON public.account_privacy_requests(status,id);
CREATE TRIGGER trg_privacy_updated_at BEFORE UPDATE ON public.account_privacy_requests
 FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

ALTER TABLE public.organization_permissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_application_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.verification_documents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_privacy_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.organization_permissions, public.partner_application_history, public.verification_documents,
 public.account_privacy_requests, public.profiles, public.addresses FROM PUBLIC, anon, authenticated;

-- Only the API can initialize. Read confirmed identity values from Auth, never from editable JWT metadata.
CREATE FUNCTION public.identity_initialize(p_user uuid, p_session uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE identity_data jsonb;
BEGIN
 SELECT to_jsonb(u) INTO identity_data FROM auth.users u WHERE u.id=p_user;
 IF identity_data IS NULL OR COALESCE((identity_data->>'is_anonymous')::boolean,false)
    OR NULLIF(identity_data->>'deleted_at','') IS NOT NULL
    OR (identity_data->>'banned_until')::timestamptz > now() THEN RETURN false; END IF;
 IF p_session IS NOT NULL AND NOT EXISTS (
   SELECT 1 FROM auth.sessions s WHERE s.id=p_session AND s.user_id=p_user
     AND (s.not_after IS NULL OR s.not_after > now())
 ) THEN RETURN false; END IF;
 INSERT INTO public.profiles(id,full_name,email,phone_e164,phone_verified)
 VALUES (p_user,'TailorPath user',CASE WHEN identity_data->>'email_confirmed_at' IS NOT NULL THEN identity_data->>'email' END,
  CASE WHEN identity_data->>'phone_confirmed_at' IS NOT NULL AND identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$'
  THEN '+' || ltrim(identity_data->>'phone','+') END,false)
 ON CONFLICT (id) DO NOTHING;
 UPDATE public.profiles p SET
   email=CASE WHEN identity_data->>'email_confirmed_at' IS NOT NULL THEN identity_data->>'email' END,
   phone_e164=CASE WHEN identity_data->>'phone_confirmed_at' IS NOT NULL AND identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$'
      THEN '+' || ltrim(identity_data->>'phone','+') END,
   phone_verified=(identity_data->>'phone_confirmed_at' IS NOT NULL AND COALESCE(identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$',false))
 WHERE p.id=p_user AND p.account_status='active' AND
   (p.email,p.phone_e164,p.phone_verified) IS DISTINCT FROM (
     CASE WHEN identity_data->>'email_confirmed_at' IS NOT NULL THEN identity_data->>'email' END,
     CASE WHEN identity_data->>'phone_confirmed_at' IS NOT NULL AND identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$'
          THEN '+' || ltrim(identity_data->>'phone','+') END,
     (identity_data->>'phone_confirmed_at' IS NOT NULL AND COALESCE(identity_data->>'phone' ~ '^\+?[1-9][0-9]{7,14}$',false))
   );
 IF EXISTS (SELECT 1 FROM public.profiles WHERE id=p_user AND account_status='active') THEN
   INSERT INTO public.user_roles(user_id,role_id) SELECT p_user,id FROM public.roles WHERE code='customer' ON CONFLICT DO NOTHING;
   INSERT INTO public.user_preferences(user_id) VALUES (p_user) ON CONFLICT DO NOTHING;
   INSERT INTO public.notification_preferences(user_id) VALUES (p_user) ON CONFLICT DO NOTHING;
 END IF;
 RETURN true;
END $$;

CREATE OR REPLACE FUNCTION public.app_current_user_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT p.id FROM public.profiles p WHERE p.id=CASE WHEN session_user::text NOT IN ('authenticator','anon','authenticated')
  AND current_setting('role',true) NOT IN ('anon','authenticated')
  THEN COALESCE(NULLIF(current_setting('app.current_user_id',true),'')::uuid,auth.uid()) ELSE auth.uid() END
 AND p.account_status='active'
 AND (current_setting('request.jwt.claims',true) IS NULL OR
   coalesce(NULLIF(current_setting('request.jwt.claims',true),''),'{}')::jsonb->>'session_id' IS NULL OR EXISTS (
    SELECT 1 FROM auth.sessions s WHERE s.user_id=p.id
     AND s.id::text=coalesce(NULLIF(current_setting('request.jwt.claims',true),''),'{}')::jsonb->>'session_id'
     AND (s.not_after IS NULL OR s.not_after>now())))
$$;

CREATE OR REPLACE FUNCTION public.app_has_role(p_user_id uuid,p_role_code text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT (session_user::text NOT IN ('authenticator','anon','authenticated')
         AND current_setting('role',true) NOT IN ('anon','authenticated') OR p_user_id=public.app_current_user_id())
   IS TRUE AND EXISTS (
     SELECT 1 FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id
     JOIN public.profiles p ON p.id=ur.user_id AND p.account_status='active'
     WHERE ur.user_id=p_user_id AND r.code=p_role_code AND ur.is_active AND ur.organization_id IS NULL
   )
$$;

CREATE OR REPLACE FUNCTION public.app_is_org_member(p_user_id uuid,p_org_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,public AS $$
 SELECT (session_user::text NOT IN ('authenticator','anon','authenticated')
         AND current_setting('role',true) NOT IN ('anon','authenticated') OR p_user_id=public.app_current_user_id())
   IS TRUE AND EXISTS (
     SELECT 1 FROM public.organization_members m JOIN public.organizations o ON o.id=m.organization_id AND o.is_active
     JOIN public.profiles p ON p.id=m.user_id AND p.account_status='active'
     WHERE m.user_id=p_user_id AND m.organization_id=p_org_id AND m.status='active'
   )
$$;

CREATE FUNCTION public.identity_has_permission(p_user uuid,p_permission text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS (
  SELECT 1 FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id
  JOIN public.profiles p ON p.id=ur.user_id AND p.account_status='active'
  LEFT JOIN public.role_permissions rp ON rp.role_id=r.id
  LEFT JOIN public.permissions perm ON perm.id=rp.permission_id
  WHERE ur.user_id=p_user AND ur.is_active AND ur.organization_id IS NULL
    AND (r.code='super_admin' OR perm.code=p_permission)
 )
$$;

CREATE FUNCTION public.identity_audit(p_actor uuid,p_action text,p_entity text,p_id uuid,p_request text,p_after jsonb DEFAULT NULL)
RETURNS void LANGUAGE sql SET search_path=pg_catalog,public AS $$
 INSERT INTO public.audit_logs(actor_user_id,action,entity_type,entity_id,request_id,after_state)
 VALUES (p_actor,p_action,p_entity,p_id,p_request,p_after)
$$;

CREATE FUNCTION public.identity_address_default(p_user uuid,p_id uuid,p_delivery boolean,p_service boolean)
RETURNS public.addresses LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result public.addresses;
BEGIN
 PERFORM 1 FROM public.profiles WHERE id=p_user AND account_status='active' FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO result FROM public.addresses WHERE id=p_id AND user_id=p_user AND deleted_at IS NULL FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.addresses SET
   is_default=is_default AND NOT p_delivery,
   is_service_default=is_service_default AND NOT p_service
 WHERE user_id=p_user AND id<>p_id AND deleted_at IS NULL
   AND ((p_delivery AND is_default) OR (p_service AND is_service_default));
 UPDATE public.addresses SET is_default=is_default OR p_delivery,is_service_default=is_service_default OR p_service
 WHERE id=p_id AND user_id=p_user RETURNING * INTO result;
 RETURN result;
END $$;

-- Storage is mediated by the API for verification documents. Restrictive policy also overrides legacy permissive grants.
DO $$
BEGIN
 IF to_regclass('storage.objects') IS NOT NULL THEN
   EXECUTE 'CREATE POLICY tp_verification_api_only ON storage.objects AS RESTRICTIVE FOR ALL TO anon,authenticated
     USING (bucket_id <> ''verification-documents'') WITH CHECK (bucket_id <> ''verification-documents'')';
   EXECUTE 'CREATE POLICY tp_private_active_account ON storage.objects AS RESTRICTIVE FOR SELECT TO authenticated
      USING (bucket_id IN (''public-product-media'',''public-store-media'',''public-profile-media'',''published-videos'',''video-thumbnails'')
             OR public.app_current_user_id() IS NOT NULL)';
 END IF;
END $$;

CREATE FUNCTION public.identity_preserve_owner()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF OLD.member_role='owner' AND OLD.status='active' AND EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=OLD.organization_id AND NOT EXISTS (
      SELECT 1 FROM public.organization_members m
       WHERE m.organization_id=o.id AND m.user_id=o.owner_user_id AND m.member_role='owner' AND m.status='active'
    )
 ) THEN RAISE EXCEPTION 'An organization must retain its active owner membership' USING ERRCODE='TP409'; END IF;
 RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER trg_identity_preserve_owner AFTER UPDATE OR DELETE ON public.organization_members
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.identity_preserve_owner();

CREATE FUNCTION public.identity_org_permission(p_user uuid,p_org uuid,p_permission text)
RETURNS boolean LANGUAGE sql STABLE SET search_path=pg_catalog,public AS $$
 SELECT EXISTS (
  SELECT 1 FROM public.organization_members m JOIN public.organizations o ON o.id=m.organization_id AND o.is_active
  JOIN public.profiles p ON p.id=m.user_id AND p.account_status='active'
  WHERE m.user_id=p_user AND m.organization_id=p_org AND m.status='active'
   AND (m.member_role='owner' OR CASE WHEN m.permissions_override ? p_permission
        THEN m.permissions_override->p_permission='true'::jsonb
        ELSE EXISTS (SELECT 1 FROM public.organization_permissions op
         WHERE op.member_role=m.member_role AND op.permission_code=p_permission) END)
 )
$$;

CREATE FUNCTION public.identity_create_org(p_user uuid,p_data jsonb,p_request text)
RETURNS public.organizations LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE org public.organizations;
BEGIN
 IF NOT public.identity_has_permission(p_user,'organization.create') THEN RAISE insufficient_privilege; END IF;
 INSERT INTO public.organizations(org_type,legal_name,trade_name,slug,description,support_email,support_phone_e164,business_address,owner_user_id)
 VALUES (p_data->>'org_type',p_data->>'legal_name',p_data->>'trade_name','org-'||gen_random_uuid(),
         p_data->>'description',p_data->>'support_email',p_data->>'support_phone_e164',NULLIF(p_data->'business_address','null'::jsonb),p_user)
 RETURNING * INTO org;
 INSERT INTO public.organization_members(organization_id,user_id,member_role,joined_at) VALUES (org.id,p_user,'owner',now());
 PERFORM public.identity_audit(p_user,'organization.created','organization',org.id,p_request);
 RETURN org;
END $$;

CREATE FUNCTION public.identity_org_action(p_user uuid,p_org uuid,p_action text,p_target uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE org public.organizations; member public.organization_members; invite public.organization_invitations; result jsonb;
BEGIN
 SELECT * INTO org FROM public.organizations WHERE id=p_org FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_action IN ('suspend','reactivate') THEN
   IF NOT public.identity_has_permission(p_user,'organizations.suspend') THEN RAISE insufficient_privilege; END IF;
   UPDATE public.organizations SET is_active=(p_action='reactivate') WHERE id=p_org RETURNING to_jsonb(organizations) INTO result;
 ELSIF NOT org.is_active THEN RAISE insufficient_privilege;
 ELSIF p_action='edit' THEN
   IF NOT public.identity_org_permission(p_user,p_org,'organization.manage') THEN RAISE insufficient_privilege; END IF;
   IF p_data?'logo_path' AND org.logo_path IS DISTINCT FROM p_data->>'previous_logo_path'
     THEN RAISE EXCEPTION 'The logo changed. Reload the organization.' USING ERRCODE='TP409'; END IF;
   IF p_data?'logo_path' AND org.logo_path IS NOT NULL THEN
     INSERT INTO public.background_jobs(job_type,payload) VALUES('identity.media_cleanup',jsonb_build_object('path',org.logo_path));
   END IF;
   UPDATE public.organizations SET
     trade_name=COALESCE(p_data->>'trade_name',trade_name),legal_name=COALESCE(p_data->>'legal_name',legal_name),
     description=CASE WHEN p_data?'description' THEN p_data->>'description' ELSE description END,
     support_email=CASE WHEN p_data?'support_email' THEN p_data->>'support_email' ELSE support_email END,
     support_phone_e164=CASE WHEN p_data?'support_phone_e164' THEN p_data->>'support_phone_e164' ELSE support_phone_e164 END,
     business_address=CASE WHEN p_data?'business_address' THEN NULLIF(p_data->'business_address','null'::jsonb) ELSE business_address END,
     logo_path=CASE WHEN p_data?'logo_path' THEN p_data->>'logo_path' ELSE logo_path END
   WHERE id=p_org RETURNING to_jsonb(organizations) INTO result;
 ELSIF p_action IN ('invite','revoke_invite') THEN
   IF NOT public.identity_org_permission(p_user,p_org,'organization.members.invite') THEN RAISE insufficient_privilege; END IF;
   IF p_action='invite' THEN
     IF p_data->>'target_role' NOT IN ('manager','staff','accountant','dispatch') OR
        (p_data->>'target_role'='manager' AND org.owner_user_id<>p_user) THEN RAISE insufficient_privilege; END IF;
     UPDATE public.organization_invitations SET status='revoked' WHERE organization_id=p_org AND status='pending'
       AND lower(invitee_email)=p_data->>'email' AND (target_role<>'manager' OR org.owner_user_id=p_user);
     INSERT INTO public.organization_invitations(organization_id,invited_by,invitee_email,target_role,token_hash,expires_at)
     VALUES(p_org,p_user,p_data->>'email',p_data->>'target_role',p_data->>'digest',now()+interval '7 days') RETURNING * INTO invite;
   ELSE
     UPDATE public.organization_invitations SET status='revoked'
      WHERE organization_id=p_org AND id=p_target AND status='pending'
       AND (target_role<>'manager' OR org.owner_user_id=p_user) RETURNING * INTO invite;
     IF NOT FOUND THEN RETURN NULL; END IF;
   END IF;
   result:=to_jsonb(invite)-'token_hash';
 ELSIF p_action IN ('member','remove','transfer') THEN
   IF NOT public.identity_org_permission(p_user,p_org,'organization.members.manage') THEN RAISE insufficient_privilege; END IF;
   SELECT * INTO member FROM public.organization_members WHERE id=p_target AND organization_id=p_org AND status='active' FOR UPDATE;
   IF NOT FOUND THEN RETURN NULL; END IF;
   IF member.member_role='owner' OR member.user_id=org.owner_user_id THEN
     RAISE EXCEPTION 'Transfer ownership before changing the owner' USING ERRCODE='TP409';
   END IF;
   IF p_action='transfer' THEN
     IF org.owner_user_id<>p_user OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=member.user_id AND account_status='active')
       THEN RAISE insufficient_privilege; END IF;
     -- Professional approval is tied to the verified applicant, so ownership changes require re-verification.
     UPDATE public.organizations SET owner_user_id=member.user_id,
       verification_status=CASE WHEN verification_status='approved' THEN 'reverification_required' ELSE verification_status END
       WHERE id=p_org;
     UPDATE public.organization_members SET member_role='manager',permissions_override='{}'
       WHERE organization_id=p_org AND user_id=p_user AND member_role='owner';
     UPDATE public.organization_members SET member_role='owner',permissions_override='{}'
       WHERE organization_id=p_org AND id=p_target RETURNING to_jsonb(organization_members) INTO result;
     UPDATE public.user_roles SET is_active=false,grant_status='revoked' WHERE organization_id=p_org AND is_active;
     UPDATE public.organization_invitations SET status='revoked' WHERE organization_id=p_org AND status='pending';
   ELSE
     IF org.owner_user_id<>p_user AND (member.member_role='manager' OR p_data->>'member_role'='manager' OR p_data?'permissions_override')
       THEN RAISE insufficient_privilege; END IF;
     UPDATE public.organization_members SET status=CASE WHEN p_action='remove' THEN 'removed' ELSE status END,
       member_role=COALESCE(p_data->>'member_role',member_role),
       permissions_override=COALESCE(p_data->'permissions_override',CASE WHEN p_data?'member_role' THEN '{}'::jsonb ELSE permissions_override END)
       WHERE id=p_target AND organization_id=p_org RETURNING to_jsonb(organization_members) INTO result;
     IF p_action='remove' THEN
       UPDATE public.user_roles SET is_active=false,grant_status='revoked' WHERE organization_id=p_org AND user_id=member.user_id AND is_active;
     END IF;
   END IF;
 ELSE RAISE invalid_parameter_value;
 END IF;
 PERFORM public.identity_audit(p_user,'organization.'||p_action,'organization',p_org,p_request,
   jsonb_strip_nulls(jsonb_build_object('targetId',p_target,'reason',p_data->>'reason')));
 RETURN result-'metadata'-'pan'-'gstin'-'logo_path';
END $$;

CREATE FUNCTION public.identity_respond_invite(p_user uuid,p_id uuid,p_digest text,p_accept boolean,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE invite public.organization_invitations; organization public.organizations; verified_email text;
BEGIN
 SELECT lower(email) INTO verified_email FROM public.profiles WHERE id=p_user AND account_status='active';
 SELECT i.* INTO invite FROM public.organization_invitations i
 WHERE (i.id=p_id OR (p_id IS NULL AND i.token_hash=p_digest)) AND lower(i.invitee_email)=verified_email;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO organization FROM public.organizations WHERE id=invite.organization_id FOR UPDATE;
 IF NOT organization.is_active THEN RAISE insufficient_privilege; END IF;
 SELECT i.* INTO invite FROM public.organization_invitations i WHERE i.id=invite.id FOR UPDATE;
 IF invite.status<>'pending' OR invite.expires_at<=now() THEN
   RAISE EXCEPTION 'Invitation has expired or already been used' USING ERRCODE='TP409';
 END IF;
 IF NOT public.identity_org_permission(invite.invited_by,invite.organization_id,'organization.members.invite') OR
  (invite.target_role='manager' AND invite.invited_by<>organization.owner_user_id) OR
  invite.target_role NOT IN ('manager','staff','accountant','dispatch') THEN RAISE insufficient_privilege; END IF;
 IF p_accept THEN
   INSERT INTO public.organization_members(organization_id,user_id,member_role,joined_at)
   VALUES(invite.organization_id,p_user,invite.target_role,now())
   ON CONFLICT(organization_id,user_id) DO UPDATE
    SET member_role=EXCLUDED.member_role,status='active',joined_at=now(),permissions_override='{}'
    WHERE organization_members.status IN ('removed','invited') AND organization_members.member_role<>'owner';
 END IF;
 UPDATE public.organization_invitations SET status=CASE WHEN p_accept THEN 'accepted' ELSE 'rejected' END,
  accepted_by=p_user,accepted_at=now() WHERE id=invite.id RETURNING * INTO invite;
 PERFORM public.identity_audit(p_user,'invitation.'||invite.status,'organization',invite.organization_id,p_request);
 RETURN to_jsonb(invite)-'token_hash';
END $$;

CREATE FUNCTION public.identity_partner_transition(p_actor uuid,p_id uuid,p_action text,p_reason text,p_payload jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests; org public.organizations; next_status text; role_code text; applicant_action boolean;
BEGIN
 applicant_action:=p_action IN ('submit','withdraw');
 IF NOT applicant_action AND NOT public.identity_has_permission(p_actor,'partners.approve') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO app FROM public.verification_requests
 WHERE id=p_id AND (NOT applicant_action OR applicant_user_id=p_actor) FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF NOT applicant_action AND p_actor=app.applicant_user_id THEN RAISE insufficient_privilege; END IF;
 next_status:=CASE
   WHEN p_action='submit' AND app.status IN ('submitted','resubmitted') AND p_payload=app.submitted_payload THEN app.status
   WHEN p_action='submit' AND app.status='draft' AND p_payload=app.submitted_payload THEN 'submitted'
   WHEN p_action='submit' AND app.status IN ('changes_requested','reverification_required') AND p_payload=app.submitted_payload THEN 'resubmitted'
   WHEN p_action='withdraw' AND app.status IN ('draft','submitted','under_review','changes_requested','resubmitted','reverification_required') THEN 'withdrawn'
   WHEN p_action='start_review' AND app.status IN ('submitted','resubmitted') THEN 'under_review'
   WHEN p_action IN ('approve','reject','request_changes') AND app.status='under_review' THEN
     CASE p_action WHEN 'approve' THEN 'approved' WHEN 'reject' THEN 'rejected' ELSE 'changes_requested' END
   WHEN p_action='suspend' AND app.status='approved' THEN 'suspended'
   WHEN p_action='require_reverification' AND app.status IN ('approved','suspended') THEN 'reverification_required'
 END;
 IF next_status IS NULL THEN RAISE EXCEPTION 'Application state has changed' USING ERRCODE='TP409'; END IF;
 IF next_status IN ('submitted','resubmitted') AND EXISTS (
   SELECT 1 FROM public.verification_documents WHERE application_id=app.id AND status='uploading' AND retain_until>now()
 ) THEN RAISE EXCEPTION 'Finish or remove pending uploads before submitting' USING ERRCODE='TP409'; END IF;
 IF next_status IN ('rejected','withdrawn') THEN
   UPDATE public.verification_documents SET retain_until=now()+interval '30 days'
    WHERE application_id=app.id AND status='available';
 END IF;
 IF next_status=app.status THEN RETURN to_jsonb(app)-'document_paths'; END IF;
 IF NOT applicant_action AND p_action<>'start_review' AND NULLIF(trim(p_reason),'') IS NULL
  THEN RAISE invalid_parameter_value; END IF;

 role_code:=CASE app.partner_type WHEN 'tailor_business' THEN 'tailor_owner' WHEN 'boutique' THEN 'boutique_owner'
  WHEN 'vendor' THEN 'vendor_owner' WHEN 'local_store' THEN 'vendor_owner' ELSE app.partner_type END;
 IF app.organization_id IS NOT NULL THEN
   SELECT * INTO org FROM public.organizations WHERE id=app.organization_id FOR UPDATE;
   IF next_status IN ('submitted','resubmitted','approved') AND (
     NOT org.is_active OR org.owner_user_id<>app.applicant_user_id OR
     NOT EXISTS (SELECT 1 FROM public.organization_members
      WHERE organization_id=org.id AND user_id=app.applicant_user_id AND member_role='owner' AND status='active') OR
     NOT (org.org_type=app.partner_type OR (app.partner_type='vendor' AND org.org_type IN ('local_store','wholesale_supplier','garment_manufacturer')))
   ) THEN RAISE insufficient_privilege; END IF;
 END IF;
 IF next_status IN ('submitted','resubmitted','approved') AND
   (app.partner_type IN ('tailor_business','boutique','vendor','local_store')) <> (app.organization_id IS NOT NULL)
   THEN RAISE EXCEPTION 'Select a matching business organization' USING ERRCODE='TP409'; END IF;

 IF next_status='approved' THEN
   IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id=app.applicant_user_id AND account_status='active')
     THEN RAISE EXCEPTION 'The applicant account is unavailable' USING ERRCODE='TP409'; END IF;
   IF app.organization_id IS NULL THEN
     INSERT INTO public.user_roles(user_id,role_id,granted_by)
     SELECT app.applicant_user_id,id,p_actor FROM public.roles WHERE code=role_code
     ON CONFLICT (user_id,role_id) WHERE organization_id IS NULL DO UPDATE SET is_active=true,granted_by=EXCLUDED.granted_by;
   ELSE
     INSERT INTO public.user_roles(user_id,role_id,organization_id,granted_by)
     SELECT app.applicant_user_id,id,app.organization_id,p_actor FROM public.roles WHERE code=role_code
     ON CONFLICT (user_id,role_id,organization_id) WHERE organization_id IS NOT NULL DO UPDATE SET is_active=true,granted_by=EXCLUDED.granted_by;
     UPDATE public.organizations SET verification_status='approved' WHERE id=app.organization_id;
   END IF;
 ELSIF next_status IN ('suspended','reverification_required') THEN
   UPDATE public.user_roles ur SET is_active=false,grant_status='suspended' FROM public.roles r
    WHERE r.id=ur.role_id AND r.code=role_code AND ur.user_id=app.applicant_user_id
      AND ur.organization_id IS NOT DISTINCT FROM app.organization_id;
   UPDATE public.organizations SET verification_status=next_status WHERE id=app.organization_id AND owner_user_id=app.applicant_user_id;
 END IF;
 INSERT INTO public.partner_application_history(application_id,actor_user_id,previous_status,next_status,reason)
 VALUES(app.id,p_actor,app.status,next_status,p_reason);
 UPDATE public.verification_requests SET status=next_status,
   submitted_at=CASE WHEN p_action='submit' THEN now() ELSE submitted_at END,
   reviewed_by=CASE WHEN applicant_action THEN reviewed_by ELSE p_actor END,
   reviewed_at=CASE WHEN applicant_action THEN reviewed_at ELSE now() END,
   review_notes=CASE WHEN applicant_action THEN review_notes ELSE p_reason END,
   rejection_reason=CASE WHEN next_status='rejected' THEN p_reason ELSE NULL END
 WHERE id=app.id RETURNING * INTO app;
 PERFORM public.identity_audit(p_actor,'application.'||next_status,'partner_application',app.id,p_request);
 INSERT INTO public.notifications(user_id,category,title,body,deep_link)
 VALUES(app.applicant_user_id,'partner','Partner application updated',replace(initcap(next_status),'_',' '),'/identity/partners/'||app.id);
 RETURN to_jsonb(app)-'document_paths';
END $$;

CREATE FUNCTION public.identity_user_status(p_actor uuid,p_target uuid,p_suspend boolean,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result jsonb; next_status text:=CASE WHEN p_suspend THEN 'suspended' ELSE 'active' END;
BEGIN
 IF p_actor=p_target OR NOT public.identity_has_permission(p_actor,'users.suspend') OR EXISTS (
  SELECT 1 FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id
  WHERE ur.user_id=p_target AND ur.is_active AND ur.organization_id IS NULL
    AND (r.code='super_admin' OR (r.code='admin' AND NOT public.app_has_role(p_actor,'super_admin')))
 ) THEN RAISE insufficient_privilege; END IF;
 UPDATE public.profiles SET account_status=next_status WHERE id=p_target AND account_status IN ('active','suspended')
 RETURNING jsonb_build_object('id',id,'account_status',account_status) INTO result;
 IF result IS NULL THEN RETURN NULL; END IF;
 PERFORM public.identity_audit(p_actor,'user.'||next_status,'profile',p_target,p_request,jsonb_build_object('reason',p_reason));
 RETURN result;
END $$;

CREATE FUNCTION public.identity_privacy_process(p_actor uuid,p_id uuid,p_action text,p_reason text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE item public.account_privacy_requests; next_status text; export_data jsonb;
BEGIN
 IF NOT public.identity_has_permission(p_actor,'privacy.process') THEN RAISE insufficient_privilege; END IF;
 SELECT * INTO item FROM public.account_privacy_requests WHERE id=p_id FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF item.user_id=p_actor THEN RAISE insufficient_privilege; END IF;
 next_status:=CASE
  WHEN item.status='requested' AND p_action='review' THEN 'under_review'
  WHEN item.status='under_review' AND p_action='deny' THEN 'denied'
  WHEN item.status='under_review' AND item.kind='export' AND p_action='prepare' THEN 'ready'
  WHEN item.status='under_review' AND item.kind='deletion' AND p_action='anonymize' THEN 'retention_review'
  WHEN item.status='retention_review' AND item.kind='deletion' AND p_action='finalize' THEN 'auth_erasure_queued'
  WHEN item.status='auth_erasure_queued' AND item.kind='deletion' AND p_action='finalize' THEN 'auth_erasure_queued'
 END;
 IF next_status IS NULL THEN RAISE EXCEPTION 'Privacy request state has changed' USING ERRCODE='TP409'; END IF;
 IF item.status='auth_erasure_queued' AND next_status=item.status THEN RETURN to_jsonb(item)-'export_payload'; END IF;
 IF next_status='ready' THEN
   SELECT jsonb_build_object(
     'profile',(SELECT to_jsonb(p)-'avatar_path' FROM public.profiles p WHERE id=item.user_id),
     'addresses',(SELECT COALESCE(jsonb_agg(to_jsonb(a)-'organization_id'),'[]') FROM public.addresses a WHERE user_id=item.user_id AND deleted_at IS NULL),
     'preferences',(SELECT to_jsonb(p) FROM public.user_preferences p WHERE user_id=item.user_id),
     'notifications',(SELECT to_jsonb(p) FROM public.notification_preferences p WHERE user_id=item.user_id),
     'consents',(SELECT COALESCE(jsonb_agg(to_jsonb(c)-'ip_address'-'user_agent'),'[]') FROM public.consent_records c WHERE user_id=item.user_id),
     'roles',(SELECT COALESCE(jsonb_agg(jsonb_build_object('role',r.code,'organization_id',ur.organization_id,'active',ur.is_active,'status',ur.grant_status)),'[]')
       FROM public.user_roles ur JOIN public.roles r ON r.id=ur.role_id WHERE ur.user_id=item.user_id),
     'memberships',(SELECT COALESCE(jsonb_agg(jsonb_build_object('organization_id',m.organization_id,'role',m.member_role,'status',m.status)),'[]')
       FROM public.organization_members m WHERE m.user_id=item.user_id),
     'inbox',(SELECT COALESCE(jsonb_agg(to_jsonb(n)-'user_id'-'payload'),'[]') FROM public.notifications n WHERE n.user_id=item.user_id),
     'applications',(SELECT COALESCE(jsonb_agg(jsonb_build_object('id',v.id,'type',v.partner_type,'status',v.status,'data',v.submitted_payload)),'[]')
       FROM public.verification_requests v WHERE applicant_user_id=item.user_id)
   ) INTO export_data;
 ELSIF next_status='retention_review' THEN
   PERFORM 1 FROM public.profiles WHERE id=item.user_id FOR UPDATE;
   IF EXISTS (SELECT 1 FROM public.organizations WHERE owner_user_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.orders WHERE user_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.service_bookings WHERE customer_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.financial_ledger_entries WHERE owner_user_id=item.user_id) OR
      EXISTS (SELECT 1 FROM public.disputes WHERE opened_by=item.user_id) OR
      EXISTS (SELECT 1 FROM public.profiles WHERE id=item.user_id AND avatar_path IS NOT NULL) OR
      EXISTS (SELECT 1 FROM public.verification_documents d JOIN public.verification_requests v ON v.id=d.application_id
       WHERE v.applicant_user_id=item.user_id AND d.status<>'removed')
      OR EXISTS (SELECT 1 FROM public.background_jobs WHERE job_type='identity.media_cleanup' AND status<>'completed'
       AND split_part(payload->>'path','/',1)=item.user_id::text)
   THEN RAISE EXCEPTION 'Resolve ownership, media and retained business records before anonymization' USING ERRCODE='TP409'; END IF;
   UPDATE public.profiles SET full_name='Deleted account',display_name=NULL,email=NULL,phone_e164=NULL,
     phone_verified=false,avatar_url=NULL,account_status='deleted',deleted_at=now(),last_active_workspace_id=NULL WHERE id=item.user_id;
   UPDATE public.user_roles SET is_active=false,grant_status='revoked' WHERE user_id=item.user_id;
   UPDATE public.organization_members SET status='removed',permissions_override='{}' WHERE user_id=item.user_id;
   UPDATE public.verification_requests SET submitted_payload='{}',document_paths='[]',review_notes=NULL,rejection_reason=NULL
     WHERE applicant_user_id=item.user_id;
   UPDATE public.account_privacy_requests SET export_payload=NULL,expires_at=NULL,
     status=CASE WHEN status='ready' THEN 'completed' ELSE status END
     WHERE user_id=item.user_id AND kind='export';
   DELETE FROM public.device_tokens WHERE user_id=item.user_id;
   DELETE FROM public.addresses WHERE user_id=item.user_id;
   DELETE FROM public.user_preferences WHERE user_id=item.user_id;
   DELETE FROM public.notification_preferences WHERE user_id=item.user_id;
   DELETE FROM public.notifications WHERE user_id=item.user_id;
 ELSIF next_status='auth_erasure_queued' THEN
   INSERT INTO public.background_jobs(job_type,payload)
   VALUES('identity.auth_erasure',jsonb_build_object('requestId',p_id));
 END IF;
 UPDATE public.account_privacy_requests SET status=next_status,
  resolution=CASE WHEN next_status='retention_review' THEN 'Application data anonymized. Auth and retention review outstanding.' ELSE p_reason END,
  processed_by=p_actor,export_payload=export_data,expires_at=CASE WHEN next_status='ready' THEN now()+interval '7 days' END
 WHERE id=p_id RETURNING * INTO item;
 PERFORM public.identity_audit(p_actor,'privacy.'||p_action,'privacy_request',p_id,p_request);
 RETURN to_jsonb(item)-'export_payload';
END $$;

CREATE FUNCTION public.identity_open_privacy(p_user uuid,p_kind text,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE item public.account_privacy_requests;
BEGIN
 PERFORM 1 FROM public.profiles WHERE id=p_user AND account_status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 UPDATE public.account_privacy_requests SET status='completed',export_payload=NULL
  WHERE user_id=p_user AND kind='export' AND status='ready' AND expires_at<=now();
 SELECT * INTO item FROM public.account_privacy_requests WHERE user_id=p_user AND kind=p_kind
  AND status IN ('requested','under_review','retention_review','auth_erasure_queued','ready');
 IF NOT FOUND THEN
  INSERT INTO public.account_privacy_requests(user_id,kind) VALUES(p_user,p_kind) RETURNING * INTO item;
  PERFORM public.identity_audit(p_user,'privacy.requested','privacy_request',item.id,p_request);
 END IF;
 RETURN to_jsonb(item)-'export_payload';
END $$;

-- Future PostgREST migrations must use explicit grants. All identity writes are Express-only.
REVOKE ALL ON FUNCTION public.identity_initialize(uuid,uuid),
 public.identity_has_permission(uuid,text),public.identity_audit(uuid,text,text,uuid,text,jsonb),
 public.identity_address_default(uuid,uuid,boolean,boolean),public.identity_org_permission(uuid,uuid,text),
 public.identity_create_org(uuid,jsonb,text),public.identity_org_action(uuid,uuid,text,uuid,jsonb,text),
 public.identity_respond_invite(uuid,uuid,text,boolean,text),public.identity_partner_transition(uuid,uuid,text,text,jsonb,text),
 public.identity_user_status(uuid,uuid,boolean,text,text),public.identity_privacy_process(uuid,uuid,text,text,text),
 public.identity_open_privacy(uuid,text,text) FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.identity_open_application(p_user uuid,p_type text,p_org uuid,p_key uuid,p_data jsonb,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests;
BEGIN
 PERFORM 1 FROM public.profiles WHERE id=p_user AND account_status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 IF p_org IS NOT NULL THEN
  PERFORM 1 FROM public.organizations o WHERE o.id=p_org AND o.is_active AND o.owner_user_id=p_user
   AND (o.org_type=p_type OR (p_type='vendor' AND o.org_type IN ('local_store','wholesale_supplier','garment_manufacturer'))) FOR UPDATE;
  IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 END IF;
 SELECT * INTO app FROM public.verification_requests WHERE applicant_user_id=p_user AND creation_key=p_key;
 IF FOUND AND (app.partner_type<>p_type OR app.organization_id IS DISTINCT FROM p_org) THEN
  RAISE EXCEPTION 'Application key already belongs to a different draft' USING ERRCODE='TP409';
 END IF;
 IF NOT FOUND THEN
   SELECT * INTO app FROM public.verification_requests WHERE applicant_user_id=p_user AND partner_type=p_type
    AND organization_id IS NOT DISTINCT FROM p_org AND status NOT IN ('withdrawn','rejected')
    ORDER BY created_at DESC LIMIT 1;
 END IF;
 IF NOT FOUND THEN
  INSERT INTO public.verification_requests(applicant_user_id,partner_type,organization_id,creation_key,submitted_payload)
   VALUES(p_user,p_type,p_org,p_key,p_data) RETURNING * INTO app;
  PERFORM public.identity_audit(p_user,'application.draft','partner_application',app.id,p_request);
 END IF;
 RETURN to_jsonb(app)-'document_paths';
END $$;

CREATE FUNCTION public.identity_begin_document(p_user uuid,p_application uuid,p_doc uuid,p_path text,
 p_kind text,p_type text,p_size integer,p_replace uuid)
RETURNS uuid LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE app public.verification_requests;
BEGIN
 SELECT * INTO app FROM public.verification_requests WHERE id=p_application AND applicant_user_id=p_user
  AND status IN ('draft','changes_requested','reverification_required') FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF p_kind='business_registration' AND app.partner_type NOT IN ('vendor','local_store','boutique')
   OR p_kind='certificate' AND app.partner_type NOT IN ('technician','creator','trainer')
   OR p_kind='portfolio' AND app.partner_type IN ('vendor','local_store')
   THEN RETURN NULL; END IF;
 IF p_replace IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.verification_documents WHERE id=p_replace
  AND application_id=p_application AND document_kind=p_kind AND status='available') THEN RETURN NULL; END IF;
 IF EXISTS (SELECT 1 FROM public.verification_documents WHERE application_id=p_application
   AND status IN ('uploading','available') AND id IS DISTINCT FROM p_replace
   GROUP BY application_id HAVING count(*)>=20) THEN RETURN NULL; END IF;
 INSERT INTO public.verification_documents(id,application_id,object_path,document_kind,file_type,file_size,retain_until)
 VALUES(p_doc,p_application,p_path,p_kind,p_type,p_size,now()+interval '1 day');
 RETURN p_doc;
END $$;

CREATE FUNCTION public.identity_finish_document(p_user uuid,p_application uuid,p_doc uuid,p_replace uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result jsonb;
BEGIN
 PERFORM 1 FROM public.verification_requests WHERE id=p_application AND applicant_user_id=p_user
  AND status IN ('draft','changes_requested','reverification_required') FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Application is no longer editable' USING ERRCODE='TP409'; END IF;
 IF p_replace IS NOT NULL THEN
  UPDATE public.verification_documents SET status='replaced',retain_until=now()
   WHERE id=p_replace AND application_id=p_application AND status='available';
  IF NOT FOUND THEN RAISE EXCEPTION 'Document was already replaced' USING ERRCODE='TP409'; END IF;
 END IF;
 UPDATE public.verification_documents SET status='available',retain_until=NULL
 WHERE id=p_doc AND application_id=p_application AND status='uploading' AND retain_until>now()
 RETURNING to_jsonb(verification_documents)-'object_path'-'retain_until' INTO result;
 IF NOT FOUND THEN RAISE EXCEPTION 'Upload was no longer pending' USING ERRCODE='TP409'; END IF;
 PERFORM public.identity_audit(p_user,'verification_document.upload','verification_document',p_doc,p_request);
 RETURN result;
END $$;

CREATE FUNCTION public.identity_remove_document(p_user uuid,p_application uuid,p_doc uuid,p_request text)
RETURNS jsonb LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE result jsonb;
BEGIN
 PERFORM 1 FROM public.verification_requests WHERE id=p_application AND applicant_user_id=p_user
  AND status IN ('draft','changes_requested','reverification_required') FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 UPDATE public.verification_documents SET status='replaced',retain_until=now() WHERE id=p_doc AND application_id=p_application
  AND status IN ('available','uploading') RETURNING jsonb_build_object('id',id) INTO result;
 IF result IS NOT NULL THEN
  PERFORM public.identity_audit(p_user,'verification_document.remove','verification_document',p_doc,p_request);
 END IF;
 RETURN result;
END $$;
REVOKE ALL ON FUNCTION public.identity_open_application(uuid,text,uuid,uuid,jsonb,text),
 public.identity_begin_document(uuid,uuid,uuid,text,text,text,integer,uuid),
 public.identity_finish_document(uuid,uuid,uuid,uuid,text),
 public.identity_remove_document(uuid,uuid,uuid,text) FROM PUBLIC,anon,authenticated;



CREATE FUNCTION public.identity_auth_erasure_state(p_id uuid)
RETURNS TABLE(user_id uuid, auth_erased boolean) LANGUAGE sql SECURITY DEFINER
SET search_path=pg_catalog,public AS $$
 SELECT r.user_id, u.id IS NULL OR to_jsonb(u)->>'deleted_at' IS NOT NULL
 FROM public.account_privacy_requests r JOIN public.profiles p ON p.id=r.user_id AND p.account_status='deleted'
 LEFT JOIN auth.users u ON u.id=r.user_id WHERE r.id=p_id AND r.kind='deletion' AND r.status='auth_erasure_queued'
$$;

CREATE FUNCTION public.identity_auth_erasure_complete(p_id uuid)
RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
DECLARE item public.account_privacy_requests;
BEGIN
 SELECT * INTO item FROM public.account_privacy_requests WHERE id=p_id AND kind='deletion' FOR UPDATE;
 IF NOT FOUND OR item.status NOT IN ('auth_erasure_queued','completed') THEN RETURN false; END IF;
 IF item.status='completed' THEN RETURN true; END IF;
 IF NOT EXISTS (SELECT 1 FROM public.identity_auth_erasure_state(p_id) WHERE auth_erased) THEN RETURN false; END IF;
 UPDATE public.account_privacy_requests SET status='completed',resolution='Account anonymized and Auth sign-in removed.' WHERE id=p_id;
 PERFORM public.identity_audit(item.processed_by,'privacy.auth_erasure_complete','privacy_request',p_id,NULL);
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.identity_auth_erasure_state(uuid),public.identity_auth_erasure_complete(uuid)
 FROM PUBLIC,anon,authenticated;

DO $$
BEGIN
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_api') THEN
  GRANT USAGE ON SCHEMA public TO tailorpath_api;
  GRANT SELECT ON public.roles,public.permissions,public.role_permissions,public.organization_permissions TO tailorpath_api;
  GRANT SELECT,INSERT,UPDATE ON public.profiles,public.user_roles,public.user_preferences,public.notification_preferences,
   public.organizations,public.organization_members,public.organization_invitations,public.verification_requests,
   public.verification_documents,public.account_privacy_requests TO tailorpath_api;
  GRANT SELECT,INSERT,UPDATE,DELETE ON public.addresses TO tailorpath_api;
  GRANT SELECT,INSERT,DELETE ON public.notifications,public.device_tokens TO tailorpath_api;
  GRANT SELECT (job_type,status,payload),INSERT ON public.background_jobs TO tailorpath_api;
  GRANT SELECT,INSERT ON public.consent_records,public.partner_application_history,public.audit_logs TO tailorpath_api;
  GRANT SELECT ON public.categories,public.products,public.service_categories,public.local_stores,
   public.videos,public.video_media,public.creator_profiles TO tailorpath_api;
  GRANT SELECT (user_id) ON public.orders TO tailorpath_api;
  GRANT SELECT (customer_id) ON public.service_bookings TO tailorpath_api;
  GRANT SELECT (owner_user_id) ON public.financial_ledger_entries TO tailorpath_api;
  GRANT SELECT (opened_by) ON public.disputes TO tailorpath_api;
  GRANT EXECUTE ON FUNCTION public.app_is_org_member(uuid,uuid),public.app_has_role(uuid,text),
   public.identity_initialize(uuid,uuid),public.identity_has_permission(uuid,text),
   public.identity_audit(uuid,text,text,uuid,text,jsonb),public.identity_address_default(uuid,uuid,boolean,boolean),
   public.identity_org_permission(uuid,uuid,text),public.identity_create_org(uuid,jsonb,text),
   public.identity_org_action(uuid,uuid,text,uuid,jsonb,text),public.identity_respond_invite(uuid,uuid,text,boolean,text),
   public.identity_open_application(uuid,text,uuid,uuid,jsonb,text),public.identity_partner_transition(uuid,uuid,text,text,jsonb,text),
   public.identity_begin_document(uuid,uuid,uuid,text,text,text,integer,uuid),public.identity_finish_document(uuid,uuid,uuid,uuid,text),
   public.identity_remove_document(uuid,uuid,uuid,text),public.identity_user_status(uuid,uuid,boolean,text,text),
   public.identity_privacy_process(uuid,uuid,text,text,text),public.identity_open_privacy(uuid,text,text) TO tailorpath_api;
 END IF;
 IF EXISTS (SELECT FROM pg_roles WHERE rolname='tailorpath_worker') THEN
   GRANT EXECUTE ON FUNCTION public.identity_auth_erasure_state(uuid),public.identity_auth_erasure_complete(uuid),
    public.identity_audit(uuid,text,text,uuid,text,jsonb) TO tailorpath_worker;
   GRANT SELECT,UPDATE ON public.account_privacy_requests,public.verification_documents,public.organization_invitations,
    public.background_jobs TO tailorpath_worker;
   GRANT INSERT ON public.audit_logs TO tailorpath_worker;
 END IF;
END $$;
